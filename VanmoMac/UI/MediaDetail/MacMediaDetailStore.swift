import SwiftUI
import SwiftData
import VanmoCore

struct MacMediaDetailContent {
    var enrichedOverview: String?
    var enrichedGenres: [String]
    var year: Int?
    var rating: Double?
    var contentRating: String?
    var logoURL: URL?
    var backdropURLs: [URL]
    var castMembers: [CastMemberDisplay]
    var seasons: [SeasonInfo]
    var collections: [ServerMediaItem]

    var backdropURL: URL? { backdropURLs.first }
}

@MainActor
final class MacMediaDetailSummaryState: ObservableObject {
    @Published var content: MacMediaDetailContent?
    @Published var isLoading = false
}

@MainActor
final class MacMediaDetailCastState: ObservableObject {
    @Published var members: [CastMemberDisplay] = []
}

@MainActor
final class MacMediaDetailCollectionState: ObservableObject {
    @Published var items: [ServerMediaItem] = []
}

@MainActor
final class MacMediaDetailEpisodeState: ObservableObject {
    @Published var seasons: [SeasonInfo] = []
    @Published var selectedSeason: Int?
    @Published var episodes: [EpisodeInfo] = []
    @Published var isLoading = false
    @Published var isLoadingMore = false
    @Published var hasMore = false
    @Published var totalCount = 0
}

@MainActor
final class MacMediaDetailTechnicalState: ObservableObject {
    @Published var videoWidth: Int?
    @Published var videoHeight: Int?
    @Published var videoCodec: String?
    @Published var videoBitDepth: Int?
    @Published var bitRate: Int?
    @Published var dynamicRange: String?
    @Published var audioTracks: [AudioTrackInfo] = []
    @Published var episodeFileNameHint: String?
}

@MainActor
final class MacMediaDetailActionState: ObservableObject {
    @Published var isRefreshingMetadata = false
    @Published var refreshErrorMessage: String?
}

@MainActor
final class MacMediaDetailStore: ObservableObject {
    let summaryState = MacMediaDetailSummaryState()
    let castState = MacMediaDetailCastState()
    let collectionState = MacMediaDetailCollectionState()
    let episodeState = MacMediaDetailEpisodeState()
    let technicalState = MacMediaDetailTechnicalState()
    let actionState = MacMediaDetailActionState()

    var content: MacMediaDetailContent? {
        get {
            guard var value = summaryState.content else { return nil }
            value.castMembers = castState.members
            value.seasons = episodeState.seasons
            value.collections = collectionState.items
            return value
        }
        set {
            summaryState.content = newValue.map {
                MacMediaDetailContent(
                    enrichedOverview: $0.enrichedOverview,
                    enrichedGenres: $0.enrichedGenres,
                    year: $0.year,
                    rating: $0.rating,
                    contentRating: $0.contentRating,
                    logoURL: $0.logoURL,
                    backdropURLs: $0.backdropURLs,
                    castMembers: [],
                    seasons: [],
                    collections: []
                )
            }
            castState.members = newValue?.castMembers ?? []
            episodeState.seasons = newValue?.seasons ?? []
            collectionState.items = newValue?.collections ?? []
        }
    }

    var isLoading: Bool {
        get { summaryState.isLoading }
        set { summaryState.isLoading = newValue }
    }

    var selectedSeason: Int? {
        get { episodeState.selectedSeason }
        set { episodeState.selectedSeason = newValue }
    }

    var seasonEpisodes: [EpisodeInfo] {
        get { episodeState.episodes }
        set { episodeState.episodes = newValue }
    }

    var isLoadingEpisodes: Bool {
        get { episodeState.isLoading }
        set { episodeState.isLoading = newValue }
    }

    var isLoadingMoreEpisodes: Bool {
        get { episodeState.isLoadingMore }
        set { episodeState.isLoadingMore = newValue }
    }

    var hasMoreEpisodes: Bool {
        get { episodeState.hasMore }
        set { episodeState.hasMore = newValue }
    }

    var episodeTotalCount: Int {
        get { episodeState.totalCount }
        set { episodeState.totalCount = newValue }
    }

    @Published private(set) var isUpdatingFavorite = false
    @Published private(set) var isUpdatingWatched = false
    /// 详情心形以 Store 为准：Home 临时 MediaItem 的 isFavorite 不会可靠驱动 SwiftUI 刷新。
    @Published private(set) var isFavorite = false
    @Published var favoriteErrorMessage: String?

    var isRefreshingMetadata: Bool {
        get { actionState.isRefreshingMetadata }
        set { actionState.isRefreshingMetadata = newValue }
    }

    var refreshErrorMessage: String? {
        get { actionState.refreshErrorMessage }
        set { actionState.refreshErrorMessage = newValue }
    }

    private var loadedKey: String?
    private var loadGeneration = 0
    private var episodeStartIndex = 0
    private var episodeLoadGeneration = 0
    private var modelContextRef: ModelContext?
    private var manualEpisodesByID: [String: MediaItem] = [:]
    private var metadataCacheRecord: MetadataCacheRecord?
    private var metadataRootDirectory: URL?
    private var initialEpisodeTask: Task<Void, Never>?
    private let metadataLoader = MediaDetailProgressiveLoader()

    private let episodePageSize = 20

    var seasonNumbers: [Int] {
        (content?.seasons ?? []).map(\.seasonNumber)
    }

    var currentSeasonEpisodes: [EpisodeInfo] {
        seasonEpisodes
    }

    var nextEpisodeToPlay: EpisodeInfo? {
        let sorted = seasonEpisodes
            .sorted { ($0.seasonNumber, $0.episodeNumber) < ($1.seasonNumber, $1.episodeNumber) }
        if let inProgress = sorted.first(where: { !$0.isWatched && $0.lastPlaybackPosition > 0 }) {
            return inProgress
        }
        if let firstUnwatched = sorted.first(where: { !$0.isWatched }) {
            return firstUnwatched
        }
        return sorted.first
    }

    // MARK: - Loading

#if DEBUG
    func installDebugHeroWalkEpisodesIfNeeded(for item: MediaItem) {
        guard DownloadHeroWalkFixtures.requestedKind == .series, item.mediaType == .tvShow else { return }
        guard let episodes = try? DownloadHeroWalkFixtures.seriesEpisodes() else { return }
        if content == nil {
            content = MacMediaDetailContent(
                enrichedOverview: item.overview,
                enrichedGenres: [],
                year: item.year,
                rating: item.rating,
                contentRating: item.contentRating,
                logoURL: nil,
                backdropURLs: item.backdropURL.map { [$0] } ?? [],
                castMembers: [],
                seasons: [SeasonInfo(seasonNumber: 1)],
                collections: []
            )
        } else {
            content?.seasons = [SeasonInfo(seasonNumber: 1)]
        }
        selectedSeason = 1
        seasonEpisodes = episodes
        hasMoreEpisodes = false
        isLoadingEpisodes = false
        isLoadingMoreEpisodes = false
    }
#endif

    func load(item: MediaItem, modelContext: ModelContext, autoDownloadMetadata: Bool) async {
        // 先对齐本地 SwiftData 中的收藏与观看进度，避免游离预览对象触发服务端同步时绕过 60 秒本地保护。
        syncLocalPlaybackStates(for: item, in: modelContext)

        let key = detailKey(for: item)
        guard loadedKey != key else { return }
        loadedKey = key
        loadGeneration += 1
        let generation = loadGeneration
        defer {
            if generation == loadGeneration {
                isLoading = false
                if Task.isCancelled {
                    loadedKey = nil
                }
            }
        }

        isLoading = true
        resetEpisodePagingState()
        content = baseContent(for: item)
        technicalState.videoWidth = item.videoWidth
        technicalState.videoHeight = item.videoHeight
        technicalState.videoCodec = item.videoCodec
        technicalState.videoBitDepth = nil
        technicalState.bitRate = nil
        technicalState.dynamicRange = item.dynamicRange
        technicalState.audioTracks = item.audioTracks
        technicalState.episodeFileNameHint = nil

        async let aggregateTask: Void = performAggregate(
            item: item,
            modelContext: modelContext,
            autoDownloadMetadata: autoDownloadMetadata,
            force: false,
            generation: generation
        )
        async let serverSyncTask: Void = syncServerPlaybackStateIfNeeded(
            for: item,
            in: modelContext,
            expectedKey: key,
            expectedGeneration: generation
        )
        _ = await (aggregateTask, serverSyncTask)
    }

    func refreshMetadata(for item: MediaItem, modelContext: ModelContext, force: Bool) async {
        guard !isRefreshingMetadata else { return }
        isRefreshingMetadata = true
        defer { isRefreshingMetadata = false }
        loadGeneration += 1
        let generation = loadGeneration
        initialEpisodeTask?.cancel()
        episodeLoadGeneration += 1

        await performAggregate(
            item: item,
            modelContext: modelContext,
            autoDownloadMetadata: true,
            force: force,
            generation: generation
        )
    }

    func selectSeason(_ season: Int, item: MediaItem, modelContext: ModelContext) async {
        guard selectedSeason != season else { return }
        selectedSeason = season
        await loadSeasonEpisodes(item: item, modelContext: modelContext, reset: true)
    }

    func loadMoreEpisodes(item: MediaItem, modelContext: ModelContext) async {
        guard hasMoreEpisodes, !isLoadingMoreEpisodes, !isLoadingEpisodes else { return }
        await loadSeasonEpisodes(item: item, modelContext: modelContext, reset: false)
    }

    /// 退出播放器或刚打开详情时，用 SwiftData 中的已看和进度记录更新主条目与剧集状态。
    func syncLocalPlaybackStates(for item: MediaItem, in modelContext: ModelContext) {
        PlaybackProgressPersistence.syncState(for: item, in: modelContext)
        isFavorite = item.isFavorite

        if ManualTVShowKey.isManualSeriesId(item.seriesId) {
            loadManualShowEpisodes(item: item, modelContext: modelContext)
            return
        }
        guard item.mediaType == .tvShow, !seasonEpisodes.isEmpty else { return }
        let localEpisodes = fetchLocalEpisodes(for: item, in: modelContext)
        guard !localEpisodes.isEmpty else { return }
        seasonEpisodes = mergeLocalProgress(into: seasonEpisodes, localItems: localEpisodes)
    }

    /// 打开详情页时静默对齐媒体服务器最新观看进度，解决首页缓存或扫描列表的过期进度。
    private func syncServerPlaybackStateIfNeeded(
        for item: MediaItem,
        in modelContext: ModelContext,
        expectedKey: String,
        expectedGeneration: Int
    ) async {
        guard item.mediaType == .movie || item.mediaType == .tvEpisode,
              let serverId = item.serverId, !serverId.isEmpty,
              let connection = try? mediaServerConnectionSnapshot(for: item, in: modelContext),
              connection.type == .emby || connection.type == .jellyfin else {
            return
        }
        // 若刚刚在本地退出播放器（60 秒内），优先保留本地实时写回的进度。
        if let localPlayedAt = item.lastPlayedAt, Date().timeIntervalSince(localPlayedAt) < 60 {
            return
        }
        guard let detail = try? await EmbyItemDetailFetcher.fetchDetail(itemId: serverId, connection: connection) else {
            return
        }
        guard !Task.isCancelled,
              expectedGeneration == loadGeneration,
              loadedKey == expectedKey,
              !item.isDeleted else { return }
        if detail.lastPlaybackPosition > 0 || detail.lastPlayedAt != nil || detail.isWatchedOnServer {
            let serverDate = detail.lastPlayedAt ?? .distantPast
            let localDate = item.lastPlayedAt ?? .distantPast
            let shouldAdoptPosition = item.lastPlaybackPosition <= 0 || serverDate >= localDate
            let shouldAdoptWatched = detail.isWatchedOnServer && !item.isWatched && (item.lastPlayedAt == nil || serverDate >= localDate)
            if shouldAdoptPosition || shouldAdoptWatched {
                if shouldAdoptPosition {
                    item.lastPlaybackPosition = detail.lastPlaybackPosition
                    if let date = detail.lastPlayedAt {
                        item.lastPlayedAt = date
                    }
                    if item.duration <= 0, detail.duration > 0 {
                        item.duration = detail.duration
                    }
                }
                if shouldAdoptWatched || serverDate >= localDate {
                    item.isWatched = detail.isWatchedOnServer
                }
                if let stored = PlaybackProgressPersistence.findStoredItem(for: item, in: modelContext), stored !== item {
                    if shouldAdoptPosition {
                        stored.lastPlaybackPosition = item.lastPlaybackPosition
                        if let date = item.lastPlayedAt {
                            stored.lastPlayedAt = date
                        }
                        if stored.duration <= 0, item.duration > 0 {
                            stored.duration = item.duration
                        }
                    }
                    stored.isWatched = item.isWatched
                    try? modelContext.save()
                } else if item.modelContext != nil {
                    try? modelContext.save()
                }
            }
        }
    }

    func applySeriesWatchedState(_ isWatched: Bool, for item: MediaItem, in modelContext: ModelContext) {
        let localEpisodes = fetchLocalEpisodes(for: item, in: modelContext)
        let episodeIDs = Set(seasonEpisodes.map(\.id))
        let now = Date()
        for local in localEpisodes {
            let matchesLoaded = local.serverId.map { episodeIDs.contains($0) } ?? false
            let matchesSeries = (item.serverId != nil && local.seriesId == item.serverId) || matchesLoaded
            guard matchesSeries else { continue }
            local.isWatched = isWatched
            if isWatched {
                if local.duration > 0 { local.lastPlaybackPosition = local.duration }
                local.lastPlayedAt = now
            } else {
                local.lastPlaybackPosition = 0
            }
        }
        try? modelContext.save()

        guard !seasonEpisodes.isEmpty else { return }
        seasonEpisodes = seasonEpisodes.map { episode in
            EpisodeInfo(
                id: episode.id,
                title: episode.title,
                seasonNumber: episode.seasonNumber,
                episodeNumber: episode.episodeNumber,
                duration: episode.duration,
                overview: episode.overview,
                streamURL: episode.streamURL,
                backdropURL: episode.backdropURL,
                fileSize: episode.fileSize,
                originalFileName: episode.originalFileName,
                container: episode.container,
                remotePath: episode.remotePath,
                videoWidth: episode.videoWidth,
                videoHeight: episode.videoHeight,
                videoCodec: episode.videoCodec,
                videoBitDepth: episode.videoBitDepth,
                bitRate: episode.bitRate,
                dynamicRange: episode.dynamicRange,
                audioTracks: episode.audioTracks,
                lastPlaybackPosition: isWatched ? (episode.duration > 0 ? episode.duration : episode.lastPlaybackPosition) : 0,
                isWatched: isWatched
            )
        }
    }

    /// 缓存、详情、季和合集按完成顺序发布，避免最慢请求阻塞其它组件。
    private func performAggregate(
        item: MediaItem,
        modelContext: ModelContext,
        autoDownloadMetadata: Bool,
        force: Bool,
        generation: Int
    ) async {
        let root = (try? await MetadataCache.shared.rootDirectoryURL())
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        metadataRootDirectory = root
        modelContextRef = modelContext
        if ManualTVShowKey.isManualSeriesId(item.seriesId) {
            loadManualShowEpisodes(item: item, modelContext: modelContext)
        }
        let connection = try? mediaServerConnectionSnapshot(for: item, in: modelContext)
        let canRefresh = supportsMetadataRefresh(for: item, in: modelContext)
        let updates = metadataLoader.updates(
            for: item,
            connection: connection,
            autoDownloadMetadata: autoDownloadMetadata && canRefresh,
            force: force
        )

        for await event in updates {
            guard generation == loadGeneration, !Task.isCancelled, !item.isDeleted else { return }
            switch event {
            case .cached(let record), .metadata(let record):
                applyMetadataRecord(record, root: root, item: item)
                if episodeState.seasons.isEmpty, item.mediaType == .tvShow {
                    applySeasons(seasonInfos(from: record), item: item, modelContext: modelContext)
                }
            case .seasons(let seasons):
                applySeasons(seasons, item: item, modelContext: modelContext)
            case .collections(let collections):
                collectionState.items = collections
            case .failed(let component, let message):
                if component == .metadata {
                    refreshErrorMessage = message
                }
            case .finished:
                isLoading = false
            }
        }

        guard generation == loadGeneration else { return }
        isLoading = false
    }

    private func baseContent(for item: MediaItem) -> MacMediaDetailContent {
        let members = item.cast.prefix(5).map { name in
            CastMemberDisplay(id: name, name: name, role: nil, profileURL: nil)
        }
        return MacMediaDetailContent(
            enrichedOverview: item.overview,
            enrichedGenres: item.genres,
            year: item.year,
            rating: item.rating,
            contentRating: item.contentRating,
            logoURL: item.logoURL,
            backdropURLs: item.backdropURL.map { [$0] } ?? [],
            castMembers: members,
            seasons: [],
            collections: []
        )
    }

    private func applyMetadataRecord(
        _ record: MetadataCacheRecord,
        root: URL,
        item: MediaItem
    ) {
        metadataCacheRecord = record
        if record.source == .fanart, ManualTVShowKey.isManualSeriesId(item.seriesId) {
            for localEpisode in fetchManualShowEpisodes(for: item, in: modelContextRef) {
                LibraryMetadataEnricher.apply(record: record, to: localEpisode)
            }
        }
        if record.source == .fanart {
            LibraryMetadataEnricher.apply(record: record, to: item)
        }
        var snapshot = summaryState.content ?? baseContent(for: item)
        if let overview = record.overview, !overview.isEmpty {
            snapshot.enrichedOverview = overview
        }
        if !record.genres.isEmpty {
            snapshot.enrichedGenres = record.genres
        }
        snapshot.year = record.year ?? snapshot.year
        snapshot.rating = record.rating ?? snapshot.rating
        snapshot.contentRating = MediaCapabilityTags.normalizedContentRating(record.contentRating)
            ?? snapshot.contentRating
        snapshot.logoURL = record.resolvedLogoURL(rootDirectory: root) ?? snapshot.logoURL
        let resolvedBackdrops = record.resolvedBackdropURLs(rootDirectory: root)
        if !resolvedBackdrops.isEmpty {
            snapshot.backdropURLs = resolvedBackdrops
        } else if snapshot.backdropURLs.isEmpty, let posterFallback = record.posterRemoteURL {
            snapshot.backdropURLs = [posterFallback]
        }
        summaryState.content = snapshot

        let members = record.makeCastDisplays(rootDirectory: root)
        if !members.isEmpty {
            castState.members = members
        }

        technicalState.videoWidth = record.videoWidth ?? technicalState.videoWidth
        technicalState.videoHeight = record.videoHeight ?? technicalState.videoHeight
        technicalState.videoCodec = record.videoCodec ?? technicalState.videoCodec
        technicalState.videoBitDepth = record.videoBitDepth ?? technicalState.videoBitDepth
        technicalState.bitRate = record.bitRate ?? technicalState.bitRate
        technicalState.dynamicRange = record.dynamicRange ?? technicalState.dynamicRange
        if !record.audioTracks.isEmpty {
            technicalState.audioTracks = record.audioTracks
        }
    }

    private func applyTechnicalFields(from episodes: [EpisodeInfo]) {
        let names = episodes.compactMap(\.originalFileName).joined(separator: " ")
        technicalState.episodeFileNameHint = names.isEmpty ? nil : names

        let match = episodes.first {
            ($0.videoWidth ?? 0) > 0 || ($0.videoHeight ?? 0) > 0 || $0.videoCodec != nil
        }
        guard let match else { return }

        technicalState.videoWidth = technicalState.videoWidth ?? match.videoWidth
        technicalState.videoHeight = technicalState.videoHeight ?? match.videoHeight
        technicalState.videoCodec = technicalState.videoCodec ?? match.videoCodec
        technicalState.videoBitDepth = technicalState.videoBitDepth ?? match.videoBitDepth
        technicalState.bitRate = technicalState.bitRate ?? match.bitRate
        technicalState.dynamicRange = technicalState.dynamicRange ?? match.dynamicRange
        if technicalState.audioTracks.isEmpty && !match.audioTracks.isEmpty {
            technicalState.audioTracks = match.audioTracks
        }
    }

    private func applySeasons(
        _ seasons: [SeasonInfo],
        item: MediaItem,
        modelContext: ModelContext
    ) {
        guard !seasons.isEmpty else { return }
        episodeState.seasons = seasons
        let previousSeason = selectedSeason
        if let previousSeason, seasons.contains(where: { $0.seasonNumber == previousSeason }) {
            selectedSeason = previousSeason
        } else {
            selectedSeason = seasons.first?.seasonNumber
        }

        initialEpisodeTask?.cancel()
        initialEpisodeTask = Task { [weak self] in
            guard let self else { return }
            await loadSeasonEpisodes(item: item, modelContext: modelContext, reset: true)
        }
    }

    func invalidate() {
        loadGeneration += 1
        episodeLoadGeneration += 1
        loadedKey = nil
        initialEpisodeTask?.cancel()
        isLoading = false
        isLoadingEpisodes = false
        isLoadingMoreEpisodes = false
    }

    private func resetEpisodePagingState() {
        initialEpisodeTask?.cancel()
        episodeLoadGeneration += 1
        selectedSeason = nil
        seasonEpisodes = []
        isLoadingEpisodes = false
        isLoadingMoreEpisodes = false
        hasMoreEpisodes = false
        episodeTotalCount = 0
        episodeStartIndex = 0
        metadataCacheRecord = nil
        metadataRootDirectory = nil
    }

    private func loadSeasonEpisodes(item: MediaItem, modelContext: ModelContext, reset: Bool) async {
        guard !Task.isCancelled,
              loadedKey == detailKey(for: item),
              item.mediaType == .tvShow else {
            return
        }
        if ManualTVShowKey.isManualSeriesId(item.seriesId) {
            loadManualShowEpisodes(item: item, modelContext: modelContext)
            return
        }
        guard let season = selectedSeason else { return }

        if reset {
            episodeLoadGeneration += 1
            seasonEpisodes = []
            episodeStartIndex = 0
            episodeTotalCount = 0
            hasMoreEpisodes = false
            isLoadingEpisodes = true
            isLoadingMoreEpisodes = false
        } else {
            guard hasMoreEpisodes, !isLoadingMoreEpisodes, !isLoadingEpisodes else { return }
            isLoadingMoreEpisodes = true
        }

        let generation = episodeLoadGeneration
        let startIndex = reset ? 0 : episodeStartIndex

        defer {
            if generation == episodeLoadGeneration {
                isLoadingEpisodes = false
                isLoadingMoreEpisodes = false
            }
        }

        do {
            let page = try await fetchEpisodesPage(
                item: item,
                modelContext: modelContext,
                season: season,
                startIndex: startIndex,
                pageSize: episodePageSize
            )

            guard generation == episodeLoadGeneration, !item.isDeleted else { return }

            let mergedBackdrops = mergeEpisodeBackdrops(page.items, for: item)
            let localEpisodes = fetchLocalEpisodes(for: item, in: modelContext)
            let merged = mergeLocalProgress(into: mergedBackdrops, localItems: localEpisodes)
            if reset {
                seasonEpisodes = merged
            } else {
                let existingIDs = Set(seasonEpisodes.map(\.id))
                seasonEpisodes.append(contentsOf: merged.filter { !existingIDs.contains($0.id) })
            }

            let consumed = max(page.rawItemCount, page.items.count)
            episodeStartIndex = startIndex + consumed
            episodeTotalCount = max(page.totalRecordCount, episodeStartIndex)
            // 满页则继续；末页不足 pageSize，或 totalSize 回退哨兵耗尽后自然停
            hasMoreEpisodes = consumed >= episodePageSize
                && episodeStartIndex < page.totalRecordCount
            let cacheKey = MetadataCacheKey.from(item)
            Task(priority: .utility) {
                try? await MetadataCache.shared.cacheEpisodes(page.items, for: cacheKey)
            }
        } catch {
            VanmoLogger.library.error("[MacMediaDetail] Failed to load season episodes: \(error.localizedDescription)")
            guard generation == episodeLoadGeneration else { return }

            if reset, let fallback = cachedEpisodes(for: season, item: item), !fallback.isEmpty {
                let localEpisodes = fetchLocalEpisodes(for: item, in: modelContext)
                seasonEpisodes = mergeLocalProgress(into: fallback, localItems: localEpisodes)
                episodeStartIndex = fallback.count
                episodeTotalCount = fallback.count
                hasMoreEpisodes = false
            } else if reset {
                seasonEpisodes = []
                episodeTotalCount = 0
                hasMoreEpisodes = false
            }
            // loadMore 失败保留 hasMore，便于再次滚动重试
        }

        applyTechnicalFields(from: seasonEpisodes)
    }

    private func fetchManualShowEpisodes(for item: MediaItem, in modelContext: ModelContext?) -> [MediaItem] {
        guard let modelContext,
              let seriesId = item.seriesId,
              let connectionId = item.sourceConnectionId else {
            return []
        }
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { media in
                media.sourceConnectionId == connectionId && media.seriesId == seriesId
            }
        )
        return ((try? modelContext.fetch(descriptor)) ?? [])
            .filter { !$0.isDeleted && $0.isInLibrary && $0.mediaType == .tvEpisode }
            .sorted(by: ScannedShowGrouping.episodeSortPredicate)
    }

    private func loadManualShowEpisodes(item: MediaItem, modelContext: ModelContext) {
        let localEpisodes = fetchManualShowEpisodes(for: item, in: modelContext)
        manualEpisodesByID = Dictionary(
            localEpisodes.map { ep in
                (ep.serverId ?? ep.id.uuidString, ep)
            },
            uniquingKeysWith: { first, _ in first }
        )
        episodeState.seasons = [SeasonInfo(seasonNumber: 1)]
        selectedSeason = 1
        seasonEpisodes = localEpisodes.enumerated().map { idx, ep in
            EpisodeInfo(
                id: ep.serverId ?? ep.id.uuidString,
                title: ep.episodeTitle ?? ep.originalFileName ?? ep.title,
                seasonNumber: 1,
                episodeNumber: ep.episodeNumber ?? (idx + 1),
                duration: ep.duration,
                overview: nil,
                streamURL: ep.fileURL,
                backdropURL: ep.posterURL,
                fileSize: ep.fileSize,
                originalFileName: ep.originalFileName,
                container: ep.container,
                remotePath: ep.serverId,
                videoWidth: ep.videoWidth,
                videoHeight: ep.videoHeight,
                videoCodec: ep.videoCodec,
                dynamicRange: ep.dynamicRange,
                audioTracks: ep.audioTracks,
                lastPlaybackPosition: ep.lastPlaybackPosition,
                isWatched: ep.isWatched
            )
        }
        episodeTotalCount = seasonEpisodes.count
        hasMoreEpisodes = false
        isLoadingEpisodes = false
        isLoadingMoreEpisodes = false
        applyTechnicalFields(from: seasonEpisodes)
    }

    private func fetchLocalEpisodes(for item: MediaItem, in modelContext: ModelContext) -> [MediaItem] {
        let sourceConnectionId = item.sourceConnectionId
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { mediaItem in
                mediaItem.sourceConnectionId == sourceConnectionId
            }
        )
        return ((try? modelContext.fetch(descriptor)) ?? []).filter { $0.mediaType == .tvEpisode }
    }

    private func mergeLocalProgress(into episodes: [EpisodeInfo], localItems: [MediaItem]) -> [EpisodeInfo] {
        guard !localItems.isEmpty else { return episodes }
        var byServerId: [String: MediaItem] = [:]
        var byURL: [String: MediaItem] = [:]
        for local in localItems {
            if let serverId = local.serverId {
                byServerId[serverId] = local
            }
            byURL[local.fileURL.standardizedFileURL.absoluteString] = local
        }

        return episodes.map { episode in
            let local = byServerId[episode.id] ?? byURL[episode.streamURL.standardizedFileURL.absoluteString]
            guard let local else { return episode }

            let mergedWatched: Bool
            let mergedPosition: TimeInterval
            if local.lastPlayedAt != nil {
                mergedWatched = local.isWatched
                mergedPosition = local.lastPlaybackPosition
            } else {
                mergedWatched = episode.isWatched || local.isWatched
                mergedPosition = max(episode.lastPlaybackPosition, local.lastPlaybackPosition)
            }
            guard mergedWatched != episode.isWatched || mergedPosition != episode.lastPlaybackPosition else {
                return episode
            }
            return EpisodeInfo(
                id: episode.id,
                title: episode.title,
                seasonNumber: episode.seasonNumber,
                episodeNumber: episode.episodeNumber,
                duration: episode.duration,
                overview: episode.overview,
                streamURL: episode.streamURL,
                backdropURL: episode.backdropURL,
                fileSize: episode.fileSize,
                originalFileName: episode.originalFileName,
                container: episode.container,
                remotePath: episode.remotePath,
                videoWidth: episode.videoWidth,
                videoHeight: episode.videoHeight,
                videoCodec: episode.videoCodec,
                videoBitDepth: episode.videoBitDepth,
                bitRate: episode.bitRate,
                dynamicRange: episode.dynamicRange,
                audioTracks: episode.audioTracks,
                lastPlaybackPosition: mergedPosition,
                isWatched: mergedWatched
            )
        }
    }

    private func fetchEpisodesPage(
        item: MediaItem,
        modelContext: ModelContext,
        season: Int,
        startIndex: Int,
        pageSize: Int
    ) async throws -> EpisodePage {
        guard let seriesServerId = item.serverId else {
            throw NetworkError.notConnected
        }

        let snapshot = try? mediaServerConnectionSnapshot(for: item, in: modelContext)

        switch item.fileURL.host {
        case "plex-series":
            if let seasonKey = content?.seasons.first(where: { $0.seasonNumber == season })?.serverId {
                if let snapshot {
                    return try await PlexEpisodeFetcher.fetchEpisodesPage(
                        seasonRatingKey: seasonKey,
                        seasonNumber: season,
                        startIndex: startIndex,
                        pageSize: pageSize,
                        connection: snapshot
                    )
                }
                return try await PlexEpisodeFetcher.fetchEpisodesPage(
                    seasonRatingKey: seasonKey,
                    seasonNumber: season,
                    startIndex: startIndex,
                    pageSize: pageSize
                )
            }

            // cache 季列表无 ratingKey 时回退：拉全量再按季切片
            let all: [EpisodeInfo]
            if let snapshot {
                all = try await PlexEpisodeFetcher.fetchEpisodes(
                    seriesRatingKey: seriesServerId,
                    connection: snapshot
                )
            } else {
                all = try await PlexEpisodeFetcher.fetchEpisodes(seriesRatingKey: seriesServerId)
            }
            let filtered = all
                .filter { $0.seasonNumber == season }
                .sorted { $0.episodeNumber < $1.episodeNumber }
            let slice = Array(filtered.dropFirst(startIndex).prefix(pageSize))
            return EpisodePage(items: slice, totalRecordCount: filtered.count, rawItemCount: slice.count)
        default:
            if let snapshot {
                return try await EmbyEpisodeFetcher.fetchEpisodesPage(
                    seriesId: seriesServerId,
                    season: season,
                    startIndex: startIndex,
                    pageSize: pageSize,
                    connection: snapshot
                )
            }
            return try await EmbyEpisodeFetcher.fetchEpisodesPage(
                seriesId: seriesServerId,
                season: season,
                startIndex: startIndex,
                pageSize: pageSize
            )
        }
    }

    private func seasonInfos(from record: MetadataCacheRecord) -> [SeasonInfo] {
        Array(Set(record.episodes.map(\.seasonNumber)))
            .sorted()
            .map { SeasonInfo(seasonNumber: $0) }
    }

    private func cachedEpisodes(for season: Int, item: MediaItem) -> [EpisodeInfo]? {
        guard let record = metadataCacheRecord,
              let root = metadataRootDirectory,
              item.mediaType == .tvShow,
              !record.episodes.isEmpty else {
            return nil
        }
        return record.episodes
            .filter { $0.seasonNumber == season }
            .map { $0.makeEpisodeInfo(rootDirectory: root) }
            .sorted { $0.episodeNumber < $1.episodeNumber }
    }

    private func mergeEpisodeBackdrops(_ loaded: [EpisodeInfo], for item: MediaItem) -> [EpisodeInfo] {
        guard let record = metadataCacheRecord,
              let root = metadataRootDirectory,
              item.mediaType == .tvShow,
              !record.episodes.isEmpty else {
            return loaded
        }

        let cachedByID = Dictionary(record.episodes.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        return loaded.map { episode in
            guard episode.backdropURL == nil, let cached = cachedByID[episode.id] else {
                return episode
            }
            let cachedEpisode = cached.makeEpisodeInfo(rootDirectory: root)
            return EpisodeInfo(
                id: episode.id,
                title: episode.title,
                seasonNumber: episode.seasonNumber,
                episodeNumber: episode.episodeNumber,
                duration: episode.duration,
                overview: episode.overview,
                streamURL: episode.streamURL,
                backdropURL: cachedEpisode.backdropURL,
                fileSize: episode.fileSize,
                originalFileName: episode.originalFileName,
                container: episode.container,
                remotePath: episode.remotePath,
                videoWidth: episode.videoWidth,
                videoHeight: episode.videoHeight,
                videoCodec: episode.videoCodec,
                videoBitDepth: episode.videoBitDepth,
                bitRate: episode.bitRate,
                dynamicRange: episode.dynamicRange,
                audioTracks: episode.audioTracks,
                lastPlaybackPosition: episode.lastPlaybackPosition,
                isWatched: episode.isWatched
            )
        }
    }

    // MARK: - User actions

    func toggleFavorite(for item: MediaItem, modelContext: ModelContext) async {
        guard !isUpdatingFavorite else { return }
        isUpdatingFavorite = true
        defer { isUpdatingFavorite = false }

        let targetFavorite = !isFavorite

        do {
            let snapshot = try? mediaServerConnectionSnapshot(for: item, in: modelContext)
            let writeMediaServer = snapshot != nil || (!item.isFavoriteCloudSynced && item.serverId != nil)
            if writeMediaServer {
                try await EmbyFavoriteUpdater.setFavorite(
                    item,
                    isFavorite: targetFavorite,
                    connection: snapshot
                )
            }
            try persistFavoriteState(
                for: item,
                isFavorite: targetFavorite,
                in: modelContext
            )
            if item.isFavoriteCloudSynced {
                CloudSyncCoordinator.shared.markMediaFavoriteChanged(item, in: modelContext)
            }
            try modelContext.save()
            if item.isFavoriteCloudSynced {
                CloudSyncCoordinator.shared.requestSync(reason: "favorite", context: modelContext)
            }
            isFavorite = targetFavorite
            NotificationCenter.default.post(name: .mediaFavoriteDidChange, object: item.id)
        } catch {
            favoriteErrorMessage = error.localizedDescription
        }
    }

    /// Home 文件夹预览等入口的 MediaItem 可能未插入 SwiftData；仅改内存对象无法被 Favorites 查询到。
    /// 对齐 iOS `updateStoredFavoriteState`：按 serverId 更新已存记录，必要时 insert。
    private func persistFavoriteState(
        for item: MediaItem,
        isFavorite: Bool,
        in modelContext: ModelContext
    ) throws {
        item.isFavorite = isFavorite

        guard let serverId = item.serverId else {
            if item.modelContext == nil, isFavorite {
                modelContext.insert(item)
            }
            return
        }

        let sourceConnectionId = item.sourceConnectionId
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { mediaItem in
                mediaItem.serverId == serverId &&
                    mediaItem.sourceConnectionId == sourceConnectionId
            }
        )
        if let storedItem = try modelContext.fetch(descriptor).first {
            storedItem.isFavorite = isFavorite
            return
        }

        if isFavorite {
            modelContext.insert(item)
        }
    }

    /// 将详情页临时 MediaItem 的收藏状态与 SwiftData 中同 serverId 记录对齐。
    private func syncFavoriteState(for item: MediaItem, in modelContext: ModelContext) {
        guard let serverId = item.serverId else {
            isFavorite = item.isFavorite
            return
        }

        let sourceConnectionId = item.sourceConnectionId
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { mediaItem in
                mediaItem.serverId == serverId &&
                    mediaItem.sourceConnectionId == sourceConnectionId
            }
        )
        guard let storedItem = try? modelContext.fetch(descriptor).first else {
            isFavorite = item.isFavorite
            return
        }

        item.isFavorite = storedItem.isFavorite
        isFavorite = storedItem.isFavorite
    }

    func toggleWatched(for item: MediaItem, modelContext: ModelContext) async {
        guard !isUpdatingWatched else { return }
        isUpdatingWatched = true
        defer { isUpdatingWatched = false }

        item.isWatched.toggle()
        if item.isWatched {
            item.lastPlaybackPosition = item.duration > 0 ? item.duration : item.lastPlaybackPosition
            item.lastPlayedAt = Date()
        } else {
            item.lastPlaybackPosition = 0
        }

        let targetItem: MediaItem
        if let stored = PlaybackProgressPersistence.findStoredItem(for: item, in: modelContext), stored !== item {
            stored.isWatched = item.isWatched
            stored.lastPlaybackPosition = item.lastPlaybackPosition
            stored.lastPlayedAt = item.lastPlayedAt
            targetItem = stored
        } else {
            targetItem = item
        }

        if item.mediaType == .tvShow {
            applySeriesWatchedState(item.isWatched, for: item, in: modelContext)
        }

        if item.serverId != nil {
            do {
                try await EmbyPlayedUpdater.setPlayed(
                    item,
                    isPlayed: item.isWatched,
                    connection: try? mediaServerConnectionSnapshot(for: item, in: modelContext)
                )
            } catch {
                VanmoLogger.network.error(
                    "[EmbyPlayback] toggle watched failed: \(error.localizedDescription)"
                )
            }
        }

        if targetItem.isProgressCloudSynced {
            CloudSyncCoordinator.shared.markMediaProgressChanged(targetItem, in: modelContext)
            try? modelContext.save()
            CloudSyncCoordinator.shared.requestSync(reason: "watched", context: modelContext)
        } else {
            try? modelContext.save()
        }
    }

    // MARK: - Item factory

    func makeCollectionItem(_ collection: ServerMediaItem, sourceConnectionId: UUID?) -> MediaItem {
        let collectionItem = ServerMediaItemMapper.makeMediaItem(from: collection)
        collectionItem.sourceConnectionId = sourceConnectionId
        return collectionItem
    }

    func makeEpisodeItem(from episode: EpisodeInfo, show: MediaItem) -> MediaItem {
        if ManualTVShowKey.isManualSeriesId(show.seriesId),
           let realItem = manualEpisodesByID[episode.id],
           !realItem.isDeleted,
           realItem.isInLibrary {
            return realItem
        }
        let episodeItem = MediaItem(
            title: show.title,
            fileURL: episode.streamURL,
            mediaType: .tvEpisode,
            duration: episode.duration
        )
        episodeItem.showTitle = show.showTitle ?? show.title
        episodeItem.seasonNumber = episode.seasonNumber
        episodeItem.episodeNumber = episode.episodeNumber
        episodeItem.episodeTitle = episode.title
        episodeItem.posterURL = show.posterURL
        episodeItem.seriesPosterURL = show.posterURL
        episodeItem.backdropURL = episode.backdropURL ?? show.backdropURL
        episodeItem.serverId = episode.id
        episodeItem.seriesId = show.serverId ?? show.seriesId
        episodeItem.sourceConnectionId = show.sourceConnectionId
        episodeItem.lastPlaybackPosition = episode.lastPlaybackPosition
        episodeItem.isWatched = episode.isWatched
        return episodeItem
    }

    // MARK: - Support

    private func detailKey(for item: MediaItem) -> String {
        if let serverId = item.serverId {
            return "server:\(serverId)"
        }
        return "local:\(item.id.uuidString)"
    }

    private func supportsMetadataRefresh(for item: MediaItem, in modelContext: ModelContext) -> Bool {
        if (try? mediaServerConnectionSnapshot(for: item, in: modelContext)) != nil {
            return true
        }
        return MetadataRefreshCoordinator.supportsRefresh(for: item)
    }

    private func mediaServerConnectionSnapshot(
        for item: MediaItem,
        in modelContext: ModelContext
    ) throws -> MediaServerConnectionSnapshot? {
        try MediaServerConnectionResolver.snapshot(for: item, in: modelContext)
    }

}

extension Notification.Name {
    /// 与 iOS 共用通知名字符串。Mac 端 `object` 传 `MediaItem.id`（UUID）；接收方当前忽略 object。
    static let mediaFavoriteDidChange = Notification.Name("mediaFavoriteDidChange")
}
