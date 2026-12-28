import Foundation

public struct ScannedShowGroupKey: Hashable, Sendable {
    public let connectionId: UUID?
    public let parentDirectory: String
    public let showTitle: String

    public init(connectionId: UUID?, parentDirectory: String, showTitle: String) {
        self.connectionId = connectionId
        self.parentDirectory = parentDirectory
        self.showTitle = showTitle
    }

    public var id: String {
        "\(connectionId?.uuidString ?? "")|\(parentDirectory)|\(showTitle)"
    }
}

public struct ScannedShowSummary: Identifiable, Sendable, Equatable {
    public let connectionId: UUID?
    public let parentDirectory: String
    public let title: String
    public let episodeCount: Int
    public let posterURL: URL?
    public let rating: Double?
    public let representativeServerId: String?

    public var id: String {
        "\(connectionId?.uuidString ?? "")|\(parentDirectory)|\(title)"
    }

    public var groupKey: ScannedShowGroupKey {
        ScannedShowGroupKey(
            connectionId: connectionId,
            parentDirectory: parentDirectory,
            showTitle: title
        )
    }

    public init(
        connectionId: UUID?,
        parentDirectory: String,
        title: String,
        episodeCount: Int,
        posterURL: URL?,
        rating: Double?,
        representativeServerId: String?
    ) {
        self.connectionId = connectionId
        self.parentDirectory = parentDirectory
        self.title = title
        self.episodeCount = episodeCount
        self.posterURL = posterURL
        self.rating = rating
        self.representativeServerId = representativeServerId
    }
}

public enum ManualTVShowKey {
    public static let prefix = "manual-tv:"

    public static func normalizedTitle(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func make(showTitle: String) -> String {
        prefix + normalizedTitle(showTitle).lowercased()
    }

    public static func isManualSeriesId(_ seriesId: String?) -> Bool {
        guard let seriesId else { return false }
        return seriesId.hasPrefix(prefix)
    }

    public static func isManualEpisode(_ item: MediaItem) -> Bool {
        item.mediaType == .tvEpisode && isManualSeriesId(item.seriesId)
    }

    public static func metadataCacheKey(connectionId: UUID, showTitle: String) -> MetadataCacheKey {
        let seriesId = make(showTitle: showTitle)
        return MetadataCacheKey(
            cacheKey: "server:\(connectionId.uuidString):\(seriesId)",
            serverId: seriesId,
            sourceConnectionId: connectionId,
            fileURLString: nil,
            tmdbID: nil
        )
    }
}

public enum ScannedShowGrouping {
    public static func normalizedShowTitle(for item: MediaItem) -> String {
        let rawTitle = item.showTitle ?? item.title
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? item.displayTitle : trimmed
    }

    public static func parentDirectory(for item: MediaItem) -> String {
        if ManualTVShowKey.isManualSeriesId(item.seriesId), let seriesId = item.seriesId {
            return seriesId
        }
        let directParent = MediaItemFactory.parentDirectoryPath(for: item.serverId ?? "")
        if let strictTV = DirectorySemanticsParser.parseStrictTVShowEpisode(directoryPath: directParent) {
            return strictTV.showDirectoryPath
        }
        return directParent
    }

    public static func groupKey(for item: MediaItem) -> ScannedShowGroupKey {
        ScannedShowGroupKey(
            connectionId: item.sourceConnectionId,
            parentDirectory: parentDirectory(for: item),
            showTitle: normalizedShowTitle(for: item)
        )
    }

    public static func episodeSortPredicate(_ lhs: MediaItem, _ rhs: MediaItem) -> Bool {
        let lhsSeason = lhs.seasonNumber ?? Int.max
        let rhsSeason = rhs.seasonNumber ?? Int.max
        if lhsSeason != rhsSeason {
            return lhsSeason < rhsSeason
        }

        let lhsEpisode = lhs.episodeNumber ?? Int.max
        let rhsEpisode = rhs.episodeNumber ?? Int.max
        if lhsEpisode != rhsEpisode {
            return lhsEpisode < rhsEpisode
        }

        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    public static func episodeItems(from items: [MediaItem]) -> [MediaItem] {
        items.filter { $0.mediaType == .tvEpisode || $0.mediaType == .tvShow }
    }

    public static func groupedEpisodes(from items: [MediaItem]) -> [ScannedShowGroupKey: [MediaItem]] {
        Dictionary(grouping: episodeItems(from: items), by: groupKey(for:))
    }

    public static func summaries(from items: [MediaItem]) -> [ScannedShowSummary] {
        groupedEpisodes(from: items).compactMap { key, episodes in
            guard let representative = episodes.sorted(by: episodeSortPredicate).first else {
                return nil
            }
            return ScannedShowSummary(
                connectionId: key.connectionId,
                parentDirectory: key.parentDirectory,
                title: key.showTitle,
                episodeCount: episodes.count,
                posterURL: representative.seriesPosterURL ?? representative.posterURL,
                rating: representative.rating,
                representativeServerId: representative.seriesId ?? representative.serverId
            )
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    public static func previewItems(from items: [MediaItem]) -> [MediaItem] {
        groupedEpisodes(from: items).compactMap { key, episodes in
            guard let representative = episodes.sorted(by: episodeSortPredicate).first else {
                return nil
            }
            let latestAddedAt = episodes.map(\.addedAt).max() ?? representative.addedAt
            let isManual = ManualTVShowKey.isManualSeriesId(representative.seriesId)
            let previewURL: URL
            if isManual, let seriesId = representative.seriesId,
               let placeholder = URL(string: "vanmo://series/\(seriesId)") {
                previewURL = placeholder
            } else {
                previewURL = representative.fileURL
            }
            let item = MediaItem(
                title: key.showTitle,
                fileURL: previewURL,
                mediaType: .tvShow,
                fileSize: representative.fileSize,
                duration: representative.duration
            )
            item.posterURL = representative.seriesPosterURL ?? representative.posterURL
            item.seriesPosterURL = representative.seriesPosterURL
            item.backdropURL = representative.backdropURL
            item.logoURL = representative.logoURL
            item.overview = representative.overview
            item.genres = representative.genres
            item.cast = representative.cast
            item.director = representative.director
            item.originCountry = representative.originCountry
            item.year = representative.year
            item.rating = representative.rating
            item.tmdbID = representative.tmdbID
            item.showTitle = key.showTitle
            item.sourceConnectionId = representative.sourceConnectionId
            item.seriesId = representative.seriesId
            item.serverId = ManualTVShowKey.isManualSeriesId(representative.seriesId)
                ? representative.seriesId
                : representative.serverId
            item.addedAt = latestAddedAt
            return item
        }
    }

    public static func episodes(
        from items: [MediaItem],
        connectionId: UUID,
        showTitle: String,
        parentDirectory: String
    ) -> [MediaItem] {
        if ManualTVShowKey.isManualSeriesId(parentDirectory) {
            return episodeItems(from: items)
                .filter { $0.sourceConnectionId == connectionId && $0.seriesId == parentDirectory }
                .sorted(by: episodeSortPredicate)
        }
        let key = ScannedShowGroupKey(
            connectionId: connectionId,
            parentDirectory: parentDirectory,
            showTitle: showTitle
        )
        return episodeItems(from: items)
            .filter { groupKey(for: $0) == key }
            .sorted(by: episodeSortPredicate)
    }
}
