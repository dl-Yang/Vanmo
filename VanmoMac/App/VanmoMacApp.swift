import SwiftData
import SwiftUI
import VanmoCore

@main
struct VanmoMacApp: App {
    init() {
        AppLanguage.lockForCurrentProcess()
        OAuthCoordinator.shared.presentationContextProvider = AppKitOAuthPresentationContextProvider.shared
        PrefetchTemporaryStore.cleanupOrphans()
        MediaProbeBootstrap.configure()
        Task {
            await OnlineSubtitleService.shared.register(OpenSubtitlesProvider())
            await OnlineSubtitleService.shared.register(ShooterSubtitleProvider())
            await OnlineSubtitleService.shared.register(SubhdSubtitleProvider())
        }
    }

    @StateObject private var cloudSyncCoordinator = CloudSyncCoordinator.shared
    @StateObject private var appState = MacAppState()
    @StateObject private var libraryViewModel = MacLibraryViewModel()
    @StateObject private var connectionsViewModel = MacConnectionsViewModel()
    @StateObject private var searchViewModel = MacSearchViewModel()
    @StateObject private var downloadManager = DownloadManager.shared
    @StateObject private var downloadHero = MacDownloadHeroController.shared

    var sharedModelContainer: ModelContainer = ModelContainerFactory.makeSharedContainer()

    var body: some Scene {
        WindowGroup {
            VanmoMacRootView()
                .environmentObject(cloudSyncCoordinator)
                .environmentObject(appState)
                .environmentObject(libraryViewModel)
                .environmentObject(connectionsViewModel)
                .environmentObject(searchViewModel)
                .environmentObject(downloadManager)
                .environmentObject(downloadHero)
                .frame(minWidth: 960, minHeight: 640)
        }
        .windowStyle(.hiddenTitleBar)
        .modelContainer(sharedModelContainer)
        .defaultSize(width: 1200, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {}

            CommandMenu(L10n.tr("播放")) {
                Button(L10n.tr("播放/暂停")) {
                    MacPlayerCommandRouter.post(.macPlayerTogglePlayPause)
                }
                .keyboardShortcut(.space, modifiers: [])

                Button(L10n.tr("后退 15 秒")) {
                    MacPlayerCommandRouter.post(.macPlayerSkipBackward)
                }
                .keyboardShortcut(.leftArrow, modifiers: [])

                Button(L10n.tr("前进 15 秒")) {
                    MacPlayerCommandRouter.post(.macPlayerSkipForward)
                }
                .keyboardShortcut(.rightArrow, modifiers: [])

                Button(L10n.tr("跳过片头")) {
                    MacPlayerCommandRouter.post(.macPlayerSkipIntro)
                }
                .keyboardShortcut("s", modifiers: [])
                .disabled(!appState.canSkipIntro)

                Button(L10n.tr("上一集")) {
                    MacPlayerCommandRouter.post(.macPlayerPreviousEpisode)
                }
                .keyboardShortcut("[", modifiers: [])
                .disabled(!appState.canPlayPreviousEpisode)

                Button(L10n.tr("下一集")) {
                    MacPlayerCommandRouter.post(.macPlayerNextEpisode)
                }
                .keyboardShortcut("]", modifiers: [])
                .disabled(!appState.canPlayNextEpisode)

                Divider()

                Button(L10n.tr("增大音量")) {
                    MacPlayerCommandRouter.post(.macPlayerVolumeUp)
                }
                .keyboardShortcut(.upArrow, modifiers: [])

                Button(L10n.tr("减小音量")) {
                    MacPlayerCommandRouter.post(.macPlayerVolumeDown)
                }
                .keyboardShortcut(.downArrow, modifiers: [])

                Divider()

                Button(appState.isPlayerPictureInPictureActive ? L10n.tr("退出画中画") : L10n.tr("进入画中画")) {
                    MacPlayerCommandRouter.post(.macPlayerTogglePictureInPicture)
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!appState.isPlayerPresented)

                Button(L10n.tr("切换全屏")) {
                    MacPlayerCommandRouter.post(.macPlayerToggleFullScreen)
                }
                .keyboardShortcut("f", modifiers: [])

                Button(L10n.tr("关闭播放器")) {
                    MacPlayerCommandRouter.post(.macPlayerClose)
                }
                .keyboardShortcut(.escape, modifiers: [])
            }

        }

        Window(L10n.tr("下载"), id: "downloads") {
            MacDownloadManagementView()
                .environmentObject(downloadManager)
                .environmentObject(appState)
                .frame(minWidth: 600, minHeight: 520)
        }
        .windowStyle(.hiddenTitleBar)
        .modelContainer(sharedModelContainer)
        .defaultSize(width: 720, height: 640)

        Settings {
            MacSettingsWindowView()
                .environmentObject(cloudSyncCoordinator)
                .environmentObject(appState)
                .environmentObject(downloadManager)
                .frame(
                    width: MacDesignTokens.Layout.settingsWindowWidth,
                    height: MacDesignTokens.Layout.settingsWindowHeight
                )
        }
        .windowStyle(.hiddenTitleBar)
        .modelContainer(sharedModelContainer)
        .windowResizability(.contentSize)
        .defaultSize(
            width: MacDesignTokens.Layout.settingsWindowWidth,
            height: MacDesignTokens.Layout.settingsWindowHeight
        )

        MenuBarExtra {
            if appState.isPlayerPresented {
                if let title = appState.nowPlayingTitle {
                    Text(title)
                        .lineLimit(1)
                        .font(.headline)
                }

                Button(appState.isPlayerPlaying ? L10n.tr("暂停") : L10n.tr("播放")) {
                    MacPlayerCommandRouter.post(.macPlayerTogglePlayPause)
                }

                Button(L10n.tr("关闭播放器")) {
                    MacPlayerCommandRouter.post(.macPlayerClose)
                }
            } else {
                Text(L10n.tr("未在播放"))
                    .foregroundStyle(.secondary)
            }
        } label: {
            Image(systemName: appState.isPlayerPresented && appState.isPlayerPlaying ? "pause.circle" : "play.circle")
        }
    }
}
