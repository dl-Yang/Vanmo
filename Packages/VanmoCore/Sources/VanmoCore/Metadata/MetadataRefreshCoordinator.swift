import Foundation

public actor MetadataRefreshCoordinator {
    public static let shared = MetadataRefreshCoordinator()

    private let cache = MetadataCache.shared

    nonisolated public static func supportsRefresh(for item: MediaItem) -> Bool {
        resolveSource(for: item) != .unsupported
    }

    public func refresh(
        _ item: MediaItem,
        force: Bool,
        connection: MediaServerConnectionSnapshot? = nil
    ) async throws -> MetadataCacheRecord {
        let key = MetadataCacheKey.from(item)

        if !force {
            if let cached = await cache.load(for: key) {
                return cached
            }
            if await cache.isNotFound(for: key) {
                throw MetadataRefreshError.notFound
            }
        }

        let draft = try await buildDraft(for: item, key: key, connection: connection)
        let stored = try await cache.store(draft)
        await cache.scheduleImageCaching(for: stored)
        return stored
    }

    public func prepareRefreshDraft(
        _ item: MediaItem,
        force: Bool,
        connection: MediaServerConnectionSnapshot? = nil
    ) async throws -> MetadataCacheRecord? {
        let key = MetadataCacheKey.from(item)

        if !force {
            if await cache.load(for: key) != nil {
                return nil
            }
            if await cache.isNotFound(for: key) {
                return nil
            }
        }

        return try await buildDraft(for: item, key: key, connection: connection)
    }

    private func buildDraft(
        for item: MediaItem,
        key: MetadataCacheKey,
        connection: MediaServerConnectionSnapshot?
    ) async throws -> MetadataCacheRecord {
        switch Self.resolveSource(for: item, connection: connection) {
        case .embyLike:
            return try await buildEmbyLikeDraft(for: item, key: key, connection: connection)
        case .plexSeries:
            return try await buildPlexSeriesDraft(for: item, key: key, connection: connection)
        case .plexMovie:
            return try await buildPlexMovieDraft(for: item, key: key, connection: connection)
        case .fanartWikidata:
            return try await buildFanartWikidataDraft(for: item, key: key)
        case .unsupported:
            throw MetadataRefreshError.unsupportedSource
        }
    }

    private enum RefreshSource: Equatable {
        case embyLike
        case plexSeries
        case plexMovie
        case fanartWikidata
        case unsupported
    }

    private nonisolated static func resolveSource(
        for item: MediaItem,
        connection: MediaServerConnectionSnapshot? = nil
    ) -> RefreshSource {
        if ManualTVShowKey.isManualSeriesId(item.seriesId), item.sourceConnectionId != nil {
            return .fanartWikidata
        }
        if let connection, item.serverId?.isEmpty == false {
            switch connection.type {
            case .emby, .jellyfin:
                return .embyLike
            case .plex:
                return item.mediaType == .tvShow || item.fileURL.host == "plex-series" ? .plexSeries : .plexMovie
            case .iptv:
                return .unsupported
            default:
                return item.isInLibrary ? .fanartWikidata : .unsupported
            }
        }

        switch item.fileURL.host?.lowercased() {
        case "plex-series":
            return .plexSeries
        case "series", "emby-container", "emby-item":
            return .embyLike
        default:
            if isEmbyStreamItem(item) {
                return .embyLike
            }
            if isPlexStreamItem(item) {
                return .plexMovie
            }
            if item.isInLibrary && item.sourceConnectionId != nil && !item.isLiveStream &&
                (PlaybackURLResolver.isPlaceholder(item.fileURL) || item.fileURL.isFileURL) {
                return .fanartWikidata
            }
            return .unsupported
        }
    }

    private nonisolated static func isEmbyStreamItem(_ item: MediaItem) -> Bool {
        guard let serverId = item.serverId, !serverId.isEmpty,
              let baseURLStr = EmbyCredentialStore.baseURL,
              let baseHost = URL(string: baseURLStr)?.host?.lowercased(),
              let itemHost = item.fileURL.host?.lowercased() else {
            return false
        }
        return baseHost == itemHost
    }

    private nonisolated static func isPlexStreamItem(_ item: MediaItem) -> Bool {
        guard let serverId = item.serverId, !serverId.isEmpty,
              let baseURLStr = PlexCredentialStore.baseURL,
              let baseHost = URL(string: baseURLStr)?.host?.lowercased(),
              let itemHost = item.fileURL.host?.lowercased() else {
            return false
        }
        return baseHost == itemHost
    }

    private func buildEmbyLikeDraft(
        for item: MediaItem,
        key: MetadataCacheKey,
        connection: MediaServerConnectionSnapshot?
    ) async throws -> MetadataCacheRecord {
        guard let serverId = item.serverId, !serverId.isEmpty else {
            throw MetadataRefreshError.missingServerId
        }

        let detail: ServerMediaItem
        let source: MetadataSource
        if let connection {
            detail = try await EmbyItemDetailFetcher.fetchDetail(itemId: serverId, connection: connection)
            source = connection.type == .jellyfin ? .jellyfin : .emby
        } else {
            detail = try await EmbyItemDetailFetcher.fetchDetail(itemId: serverId)
            source = EmbyCredentialStore.apiPrefix.isEmpty ? .jellyfin : .emby
        }

        let castMembers = detail.castMembers.map { $0.makeCachedMember() }

        return MetadataCacheRecord(
            key: key,
            title: detail.title,
            originalTitle: detail.originalTitle,
            year: detail.year,
            overview: detail.overview,
            rating: detail.rating,
            contentRating: detail.contentRating,
            genres: detail.genres,
            director: detail.director,
            cast: detail.cast,
            castMembers: castMembers,
            originCountry: detail.originCountry,
            tmdbID: detail.tmdbID ?? item.tmdbID,
            logoLocalPath: nil,
            backdropLocalPath: nil,
            logoRemoteURL: detail.logoURL,
            backdropRemoteURL: detail.backdropURL,
            backdropRemoteURLs: detail.backdropURLs,
            posterRemoteURL: detail.posterURL,
            videoWidth: detail.videoWidth,
            videoHeight: detail.videoHeight,
            videoCodec: detail.videoCodec,
            videoBitDepth: detail.videoBitDepth,
            bitRate: detail.bitRate,
            dynamicRange: detail.dynamicRange,
            audioTracks: detail.audioTracks,
            episodes: [],
            fetchedAt: Date(),
            source: source
        )
    }

    private func buildPlexSeriesDraft(
        for item: MediaItem,
        key: MetadataCacheKey,
        connection: MediaServerConnectionSnapshot?
    ) async throws -> MetadataCacheRecord {
        guard let serverId = item.serverId, !serverId.isEmpty else {
            throw MetadataRefreshError.missingServerId
        }

        let detail = if let connection {
            try await PlexItemDetailFetcher.fetchDetail(ratingKey: serverId, connection: connection)
        } else {
            try await PlexItemDetailFetcher.fetchDetail(ratingKey: serverId)
        }
        let castMembers = makeCastMembers(from: detail.cast)

        return MetadataCacheRecord(
            key: key,
            title: detail.showTitle ?? detail.title,
            originalTitle: detail.originalTitle,
            year: detail.year,
            overview: detail.overview,
            rating: detail.rating,
            contentRating: detail.contentRating,
            genres: detail.genres,
            director: detail.director,
            cast: detail.cast,
            castMembers: castMembers,
            originCountry: detail.originCountry,
            tmdbID: detail.tmdbID ?? item.tmdbID,
            logoLocalPath: nil,
            backdropLocalPath: nil,
            logoRemoteURL: detail.logoURL,
            backdropRemoteURL: detail.backdropURL,
            backdropRemoteURLs: detail.backdropURLs,
            posterRemoteURL: detail.posterURL,
            videoWidth: detail.videoWidth,
            videoHeight: detail.videoHeight,
            videoCodec: detail.videoCodec,
            videoBitDepth: detail.videoBitDepth,
            bitRate: detail.bitRate,
            dynamicRange: detail.dynamicRange,
            audioTracks: detail.audioTracks,
            episodes: [],
            fetchedAt: Date(),
            source: .plex
        )
    }

    private func buildPlexMovieDraft(
        for item: MediaItem,
        key: MetadataCacheKey,
        connection: MediaServerConnectionSnapshot?
    ) async throws -> MetadataCacheRecord {
        guard let serverId = item.serverId, !serverId.isEmpty else {
            throw MetadataRefreshError.missingServerId
        }

        let detail = if let connection {
            try await PlexItemDetailFetcher.fetchDetail(ratingKey: serverId, connection: connection)
        } else {
            try await PlexItemDetailFetcher.fetchDetail(ratingKey: serverId)
        }
        let castMembers = makeCastMembers(from: detail.cast)

        return MetadataCacheRecord(
            key: key,
            title: detail.title,
            originalTitle: detail.originalTitle,
            year: detail.year,
            overview: detail.overview,
            rating: detail.rating,
            contentRating: detail.contentRating,
            genres: detail.genres,
            director: detail.director,
            cast: detail.cast,
            castMembers: castMembers,
            originCountry: detail.originCountry,
            tmdbID: detail.tmdbID ?? item.tmdbID,
            logoLocalPath: nil,
            backdropLocalPath: nil,
            logoRemoteURL: detail.logoURL,
            backdropRemoteURL: detail.backdropURL,
            backdropRemoteURLs: detail.backdropURLs,
            posterRemoteURL: detail.posterURL,
            videoWidth: detail.videoWidth,
            videoHeight: detail.videoHeight,
            videoCodec: detail.videoCodec,
            videoBitDepth: detail.videoBitDepth,
            bitRate: detail.bitRate,
            dynamicRange: detail.dynamicRange,
            audioTracks: detail.audioTracks,
            episodes: [],
            fetchedAt: Date(),
            source: .plex
        )
    }

    private func buildFanartWikidataDraft(for item: MediaItem, key: MetadataCacheKey) async throws -> MetadataCacheRecord {
        let isTV = item.mediaType == .tvShow || item.mediaType == .tvEpisode
        let target = LibraryMetadataTarget(
            title: isTV ? (item.showTitle ?? item.title) : item.title,
            year: item.year,
            isTV: isTV,
            tmdbID: item.tmdbID,
            cacheKey: key,
            fallbackPosterURL: item.posterURL,
            fallbackBackdropURL: item.backdropURL
        )
        switch try await LibraryMetadataEnricher.shared.buildOutcome(for: target) {
        case .found(let record):
            return record
        case .notFound:
            do {
                try await cache.markNotFound(for: key)
            } catch {
                VanmoLogger.metadata.error("[MetadataFlow] markNotFoundFailed title=\(target.title, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            }
            VanmoLogger.metadata.info("[MetadataFlow] markNotFound title=\(target.title, privacy: .public) source=detailRefresh")
            throw MetadataRefreshError.notFound
        case .failed(let error):
            throw error
        }
    }

    private func makeCastMembers(from names: [String]) -> [CachedCastMember] {
        names.map { name in
            CachedCastMember(
                id: name,
                name: name,
                role: nil,
                profileLocalPath: nil,
                profileRemoteURL: nil
            )
        }
    }
}

public enum MetadataRefreshError: LocalizedError {
    case missingServerId
    case unsupportedSource
    case notFound

    public var errorDescription: String? {
        switch self {
        case .missingServerId:
            return "无法刷新：缺少服务器媒体 ID"
        case .unsupportedSource:
            return "此来源不支持元数据刷新，请使用媒体服务器中的条目"
        case .notFound:
            return "未在 Wikidata 或 Fanart.tv 中找到匹配的元数据"
        }
    }
}
