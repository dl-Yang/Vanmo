import Combine
import SwiftData
import SwiftUI
import UIKit
import VanmoCore

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var connectionsViewModel: ConnectionsViewModel
    @EnvironmentObject private var cloudSyncCoordinator: CloudSyncCoordinator
    @ObservedObject private var islandHandoff = DownloadIslandHandoff.shared
    @State private var isTabBarHidden = false
#if DEBUG
    /// 关闭播放器后 `.task` 会随根视图重新出现而重跑；调试起播每个进程只触发一次。
    private static var didOpenDebugPlayFile = false
#endif

    var body: some View {
        ZStack(alignment: .bottom) {
            IsolatedTabHost(
                tabSelection: appState.tabSelection,
                appState: appState,
                connectionsViewModel: connectionsViewModel,
                cloudSyncCoordinator: cloudSyncCoordinator,
                modelContext: modelContext,
                onTabBarHiddenChanged: { hidden in
                    guard isTabBarHidden != hidden else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isTabBarHidden = hidden
                    }
                },
                onDownloadHeroFrameChanged: { source in
                    if DownloadHeroController.shared.sourceFrame != source {
                        DispatchQueue.main.async {
                            DownloadHeroController.shared.sourceFrame = source
                        }
                    }
                }
            )
            .ignoresSafeArea(.container, edges: .all)

            if !isTabBarHidden {
                ZStack(alignment: .bottom) {
                    CatBottomBarScrim()
                        .transition(.opacity)
                    CatGlassTabBarHost(tabSelection: appState.tabSelection)
                        .padding(.bottom, 2)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                .ignoresSafeArea(.keyboard, edges: .bottom)
            }
        }
        .statusBarHidden(islandHandoff.hidesStatusBar)
        .modifier(PlayerPresentationModifier())
        .overlay {
            DownloadHeroHost()
        }
        .overlay(alignment: .top) {
            DownloadFallbackBarHost()
        }
        .overlay(alignment: .topLeading) {
            DownloadNotchStatusBarHost()
        }
        .overlay(alignment: .top) {
            DownloadIslandRingHost()
        }
        .onOpenURL { url in
            if YandexLoginAuthenticator.shared.handleOpenURL(url) { return }
            guard url.scheme == "vanmo", url.host == "downloads" else { return }
            appState.openDownloads()
        }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { userActivity in
            _ = YandexLoginAuthenticator.shared.handleUserActivity(userActivity)
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaFavoriteDidChange)) { _ in
            // 持久化到 AppState，避免 LibraryView 未挂载时通知丢失。
            appState.notifyFavoriteDidChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .connectionLocalMediaWillDelete)) { notification in
            guard let connectionId = notification.object as? UUID else { return }
            appState.purgeMediaState(for: connectionId)
        }
        .onAppear {
            DownloadIslandHandoff.shared.applyStatusBarPolicy()
#if DEBUG
            IslandDebugDarwin.shared.openDownloadsHandler = { appState.openDownloads() }
#endif
        }
        .task {
#if DEBUG
            if ProcessInfo.processInfo.environment["VANMO_DEBUG_TAB"] == "files" {
                appState.selectedTab = .connections
            }
#endif
            connectionsViewModel.setModelContext(modelContext)
            DownloadManager.shared.configure(modelContext: modelContext)
            await DownloadManager.shared.restoreAndResume()
#if DEBUG
            let statuses = DownloadManager.shared.tasks.map(\.status.rawValue).joined(separator: ",")
            let restoreCount = DownloadManager.shared.tasks.count
            VanmoLogger.library.info("[Debug][Downloads] restore count=\(restoreCount, privacy: .public) statuses=\(statuses, privacy: .public)")
            for task in DownloadManager.shared.tasks where task.status != .completed {
                let taskID = task.id.uuidString
                let status = task.status.rawValue
                let received = task.receivedBytes
                let total = task.totalBytes
                VanmoLogger.library.info("[Debug][Downloads] restore task=\(taskID, privacy: .public) status=\(status, privacy: .public) received=\(received, privacy: .public) total=\(total, privacy: .public)")
            }
#endif
            await connectionsViewModel.attemptAutoReconnectIfNeeded()
            await cloudSyncCoordinator.performSync(reason: "app-launch", context: modelContext)
            await connectionsViewModel.loadSavedConnections()
            _ = await connectionsViewModel.activateNewlySyncedConnections()
#if DEBUG
            if let kind = DownloadHeroWalkFixtures.requestedKind {
                do {
                    let item = try DownloadHeroWalkFixtures.seedItem(kind: kind, in: modelContext)
                    appState.selectedTab = .library
                    NotificationCenter.default.post(
                        name: DownloadHeroWalkFixtures.openDetailNotification,
                        object: item.id
                    )
                    let kindName = kind.rawValue
                    VanmoLogger.library.info("[Debug][Downloads] hero walk presented kind=\(kindName, privacy: .public)")
                } catch {
                    VanmoLogger.library.error("[Debug][Downloads] hero walk seed failed")
                }
            }
            let debugPlayURL = ProcessInfo.processInfo.environment["VANMO_DEBUG_PLAY_FILE"].map { path in
                path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL.documentsDirectory.appending(path: path)
            }
            if !Self.didOpenDebugPlayFile, let url = debugPlayURL, FileManager.default.fileExists(atPath: url.path) {
                Self.didOpenDebugPlayFile = true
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
#endif
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            if newPhase == .active {
                DownloadManager.shared.resume()
                DownloadLiveActivityBridge.shared.sync(tasks: DownloadManager.shared.tasks)
                Task {
                    await cloudSyncCoordinator.performSync(reason: "foreground", context: modelContext)
                    await connectionsViewModel.loadSavedConnections()
                    _ = await connectionsViewModel.activateNewlySyncedConnections()
                }
            } else if newPhase == .inactive, oldPhase == .active {
                // Request before the home snapshot so iOS can absorb the scene into the island.
                DownloadLiveActivityBridge.shared.sync(tasks: DownloadManager.shared.tasks)
            } else if newPhase == .background {
                DownloadLiveActivityBridge.shared.sync(tasks: DownloadManager.shared.tasks)
                Task {
                    await DownloadManager.shared.suspend()
                    guard DownloadIslandHandoff.shared.isParked else { return }
                    DownloadLiveActivityBridge.shared.sync(tasks: DownloadManager.shared.tasks)
                }
            }
        }
        .sheet(item: $connectionsViewModel.pendingMissingCredentialConnection) { connection in
            AddConnectionView(viewModel: connectionsViewModel, editingConnection: connection)
        }
    }
}

private struct CatGlassTabBarHost: View {
    @ObservedObject var tabSelection: AppTabSelection

    var body: some View {
        CatGlassTabBar(selectedTab: $tabSelection.selectedTab)
    }
}

/// 每个 Tab 使用独立的 `UIHostingController`，切换仅修改 `UIView.isHidden`，
/// 完全隔离各 Tab 的 SwiftUI `ViewGraph` / `RootGeometry` / `SafeArea` / `CoreText` 布局树。
private struct IsolatedTabHost: UIViewControllerRepresentable {
    let tabSelection: AppTabSelection
    let appState: AppState
    let connectionsViewModel: ConnectionsViewModel
    let cloudSyncCoordinator: CloudSyncCoordinator
    let modelContext: ModelContext
    let onTabBarHiddenChanged: (Bool) -> Void
    let onDownloadHeroFrameChanged: (CGRect) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            tabSelection: tabSelection,
            appState: appState,
            connectionsViewModel: connectionsViewModel,
            cloudSyncCoordinator: cloudSyncCoordinator,
            modelContext: modelContext,
            onTabBarHiddenChanged: onTabBarHiddenChanged,
            onDownloadHeroFrameChanged: onDownloadHeroFrameChanged
        )
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let container = UIViewController()
        container.view.backgroundColor = .clear
        context.coordinator.attach(to: container)
        return container
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        context.coordinator.onTabBarHiddenChanged = onTabBarHiddenChanged
        context.coordinator.onDownloadHeroFrameChanged = onDownloadHeroFrameChanged
    }

    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        let tabSelection: AppTabSelection
        let appState: AppState
        let connectionsViewModel: ConnectionsViewModel
        let cloudSyncCoordinator: CloudSyncCoordinator
        let modelContext: ModelContext
        var onTabBarHiddenChanged: (Bool) -> Void
        var onDownloadHeroFrameChanged: (CGRect) -> Void

        private weak var container: UIViewController?
        private var controllers: [AppTab: UIViewController] = [:]
        private var tabBarHiddenByTab: [AppTab: Bool] = [:]
        private var activeTab: AppTab?
        private var tabCancellable: AnyCancellable?
        private var settingsPathCancellable: AnyCancellable?

        init(
            tabSelection: AppTabSelection,
            appState: AppState,
            connectionsViewModel: ConnectionsViewModel,
            cloudSyncCoordinator: CloudSyncCoordinator,
            modelContext: ModelContext,
            onTabBarHiddenChanged: @escaping (Bool) -> Void,
            onDownloadHeroFrameChanged: @escaping (CGRect) -> Void
        ) {
            self.tabSelection = tabSelection
            self.appState = appState
            self.connectionsViewModel = connectionsViewModel
            self.cloudSyncCoordinator = cloudSyncCoordinator
            self.modelContext = modelContext
            self.onTabBarHiddenChanged = onTabBarHiddenChanged
            self.onDownloadHeroFrameChanged = onDownloadHeroFrameChanged
        }

        func attach(to container: UIViewController) {
            self.container = container
            show(tab: tabSelection.selectedTab)
            tabCancellable = tabSelection.$selectedTab
                .removeDuplicates()
                .sink { [weak self] tab in
                    self?.show(tab: tab)
                }
            // 设置子页 pop 后 preference 不会再派发 false，路径回到根时同步重置 settings 的缓存态。
            settingsPathCancellable = appState.$settingsPath
                .map(\.isEmpty)
                .removeDuplicates()
                .sink { [weak self] isEmpty in
                    guard let self else { return }
#if DEBUG
                    let hidden = self.tabBarHiddenByTab[.settings] ?? false
                    VanmoLogger.library.info("[Debug][TabBar] settingsPathEmpty=\(isEmpty, privacy: .public) tabBarHidden=\(hidden, privacy: .public)")
#endif
                    guard isEmpty else { return }
                    self.tabBarHiddenByTab[.settings] = false
                    if self.activeTab == .settings {
                        self.onTabBarHiddenChanged(false)
                    }
                }
        }

        func detach() {
            tabCancellable?.cancel()
            tabCancellable = nil
            settingsPathCancellable?.cancel()
            settingsPathCancellable = nil
            for (_, vc) in controllers {
                vc.willMove(toParent: nil)
                vc.view.removeFromSuperview()
                vc.removeFromParent()
            }
            controllers.removeAll()
            tabBarHiddenByTab.removeAll()
            activeTab = nil
        }

        private func show(tab: AppTab) {
            guard let container else { return }
            if let current = activeTab, current != tab {
                controllers[current]?.view.endEditing(true)
                controllers[current]?.view.isHidden = true
            }

            let targetVC: UIViewController
            if let existing = controllers[tab] {
                targetVC = existing
            } else {
                let created = makeHostingController(for: tab)
                container.addChild(created)
                created.view.translatesAutoresizingMaskIntoConstraints = false
                container.view.addSubview(created.view)
                NSLayoutConstraint.activate([
                    created.view.leadingAnchor.constraint(equalTo: container.view.leadingAnchor),
                    created.view.trailingAnchor.constraint(equalTo: container.view.trailingAnchor),
                    created.view.topAnchor.constraint(equalTo: container.view.topAnchor),
                    created.view.bottomAnchor.constraint(equalTo: container.view.bottomAnchor)
                ])
                created.didMove(toParent: container)
                controllers[tab] = created
                targetVC = created
            }

            targetVC.view.isHidden = false
            activeTab = tab
            onTabBarHiddenChanged(tabBarHiddenByTab[tab] ?? false)
        }

        private func makeHostingController(for tab: AppTab) -> UIViewController {
            let root = TabPreferenceBridge(
                content: Self.tabRootView(for: tab),
                onTabBarHidden: { [weak self] hidden in
                    guard let self else { return }
                    self.tabBarHiddenByTab[tab] = hidden
                    if self.activeTab == tab {
                        self.onTabBarHiddenChanged(hidden)
                    }
                },
                onDownloadHeroFrame: { [weak self] frame in
                    guard let self, self.activeTab == tab else { return }
                    self.onDownloadHeroFrameChanged(frame)
                }
            )
            .tint(CatDesign.accentAmber)
            .environment(\.modelContext, modelContext)
            .environmentObject(appState)
            .environmentObject(connectionsViewModel)
            .environmentObject(cloudSyncCoordinator)
            .environmentObject(DownloadManager.shared)
            .environmentObject(DownloadHeroController.shared)

            let hosting = UIHostingController(rootView: root)
            hosting.view.backgroundColor = .clear
            return hosting
        }

        @ViewBuilder
        private static func tabRootView(for tab: AppTab) -> some View {
            switch tab {
            case .library:
                NavigationStack {
                    LibraryView()
                }
                .accessibilityIdentifier("screen.library")
            case .connections:
                NavigationStack {
                    ConnectionsView()
                }
                .accessibilityIdentifier("screen.files")
            case .search:
                NavigationStack {
                    SearchView()
                }
            case .settings:
                SettingsTabRoot()
                    .accessibilityIdentifier("screen.settings")
            }
        }
    }
}

private struct SettingsTabRoot: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        NavigationStack(path: $appState.settingsPath) {
            SettingsView()
                .navigationDestination(for: SettingsRoute.self) { route in
                    ContentView.settingsDestination(for: route)
                }
        }
    }
}

private struct TabPreferenceBridge<Content: View>: View {
    let content: Content
    let onTabBarHidden: (Bool) -> Void
    let onDownloadHeroFrame: (CGRect) -> Void

    var body: some View {
        content
            .onPreferenceChange(CatTabBarHiddenPreferenceKey.self, perform: onTabBarHidden)
            .onPreferenceChange(DownloadHeroFrameKey.self) { frames in
                if let source = frames["source"] {
                    onDownloadHeroFrame(source)
                }
            }
    }
}

extension ContentView {
    @ViewBuilder
    fileprivate static func settingsDestination(for route: SettingsRoute) -> some View {
        switch route {
        case .iCloudSync:
            ICloudSyncSettingsView()
        case .playback:
            PlaybackSettingsView()
        case .audio:
            AudioSettingsView()
        case .subtitles:
            SubtitlesSettingsView()
        case .libraryScan:
            LibraryScanSettingsView()
        case .metadataCache:
            MetadataCacheSettingsView()
        case .appearance:
            AppearanceSettingsView()
        case .storage:
            StorageDownloadsSettingsView()
        case .downloads:
            DownloadManagementView()
        }
    }
}

private struct PlayerPresentationModifier: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content
            .background {
                LandscapePlayerPresenter(
                    item: appState.currentPlayingItem,
                    promotedViewModel: appState.promotedPlayerViewModel,
                    isPresented: appState.isPlayerPresented,
                    modelContext: modelContext,
                    onDismiss: { appState.stopPlayback() }
                )
                .frame(width: 0, height: 0)
            }
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState())
        .environmentObject(ConnectionsViewModel())
        .environmentObject(CloudSyncCoordinator.shared)
        .environmentObject(DownloadManager.shared)
        .environmentObject(DownloadHeroController.shared)
}
