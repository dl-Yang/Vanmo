import SwiftUI
import Combine
import VanmoCore

/// 独立的 Tab 选中态，避免切换 Tab 时触发 `AppState.objectWillChange` 导致 4 个已挂载 Tab 全部重绘。
@MainActor
final class AppTabSelection: ObservableObject {
    @Published var selectedTab: AppTab = .library
}

@MainActor
final class AppState: ObservableObject {
    let tabSelection = AppTabSelection()

    var selectedTab: AppTab {
        get { tabSelection.selectedTab }
        set { tabSelection.selectedTab = newValue }
    }
    @Published var isPlayerPresented = false
    @Published var currentPlayingItem: MediaItem?
    @Published private(set) var promotedPlayerViewModel: PlayerViewModel?

    /// Settings tab 的导航路径。提到 `AppState` 中是为了在 `VanmoApp` 用
    /// `.id(theme)` 触发 `ContentView` 重建（用于刷新 vanmo* 颜色）时，
    /// 二级页面（如外观设置）的导航栈仍能保留，用户体验上不会被弹回根。
    @Published var settingsPath = NavigationPath()

    /// 收藏变化信号（每次 +1）。由常驻的 `ContentView` 转发 `.mediaFavoriteDidChange`
    /// 通知而来，避免 LibraryView 未挂载期间通知丢失；各页面订阅它做轻量刷新。
    @Published private(set) var favoriteChangeCount = 0

    /// 下载列表点选任务后待打开的媒体详情请求。由下载页消费并 present。
    @Published private(set) var pendingDownloadDetailRequest: DownloadRequest?

    /// 首页搜索入口请求搜索框聚焦。Search tab 首次切换时才创建 `SearchView`，所以用标志位而非一次性事件。
    @Published private(set) var pendingSearchFocus = false

    func notifyFavoriteDidChange() {
        favoriteChangeCount += 1
    }

    func focusSearch() {
        pendingSearchFocus = true
        selectedTab = .search
    }

    func consumeSearchFocusRequest() {
        pendingSearchFocus = false
    }

    func openDownloads() {
        selectedTab = .settings
        settingsPath = NavigationPath()
        settingsPath.append(SettingsRoute.downloads)
    }

    func requestDownloadDetail(for request: DownloadRequest) {
        pendingDownloadDetailRequest = request
    }

    func consumeDownloadDetailRequest() {
        pendingDownloadDetailRequest = nil
    }

    func play(_ item: MediaItem) {
        promotedPlayerViewModel = nil
        currentPlayingItem = item
        isPlayerPresented = true
        Task {
            await VideoThumbnailQueue.shared.pause()
        }
#if DEBUG
        VanmoLogger.player.info("[Debug][Player] present mediaType=\(item.mediaType.rawValue, privacy: .public) isFile=\(item.fileURL.isFileURL, privacy: .public) ext=\(item.fileURL.pathExtension.lowercased(), privacy: .public)")
#endif
    }

    func playPromotingInline(_ viewModel: PlayerViewModel) {
        viewModel.promoteToFullScreen()
        promotedPlayerViewModel = viewModel
        currentPlayingItem = viewModel.itemForPresentation
        isPlayerPresented = true
        Task {
            await VideoThumbnailQueue.shared.pause()
        }
#if DEBUG
        let item = viewModel.itemForPresentation
        VanmoLogger.player.info("[Debug][Player] promoteInline mediaType=\(item.mediaType.rawValue, privacy: .public) isFile=\(item.fileURL.isFileURL, privacy: .public) ext=\(item.fileURL.pathExtension.lowercased(), privacy: .public)")
#endif
    }

    func stopPlayback() {
        isPlayerPresented = false
        currentPlayingItem = nil
        promotedPlayerViewModel = nil
        Task {
            await VideoThumbnailQueue.shared.resume()
        }
    }

    func purgeMediaState(for connectionId: UUID) {
        if let currentPlayingItem, currentPlayingItem.sourceConnectionId == connectionId {
            stopPlayback()
        }
    }
}

/// Settings tab 内的导航路由。
enum SettingsRoute: Hashable {
    case iCloudSync
    case playback
    case audio
    case subtitles
    case libraryScan
    case metadataCache
    case appearance
    case storage
    case downloads
}

enum AppTab: Int, CaseIterable {
    case library
    case connections
    case search
    case settings

    var title: String {
        switch self {
        case .library: return L10n.tr("媒体库")
        case .connections: return L10n.tr("文件")
        case .search: return L10n.tr("搜索")
        case .settings: return L10n.tr("设置")
        }
    }

    var icon: String {
        switch self {
        case .library: return "film"
        case .connections: return "externaldrive.connected.to.line.below"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape"
        }
    }
}
