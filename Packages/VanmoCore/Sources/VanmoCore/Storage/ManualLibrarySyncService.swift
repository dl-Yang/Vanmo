import Foundation
import SwiftData

public struct ManualSyncSelectionItem: Identifiable, Hashable, Sendable {
    public let file: RemoteFile
    public let parentDirectory: String

    public var id: String {
        ScanItemPathKey.normalize(file.path)
    }

    public init(file: RemoteFile, parentDirectory: String) {
        self.file = file
        self.parentDirectory = parentDirectory
    }
}

public struct ManualSyncVideoEntry: Identifiable, Hashable, Sendable {
    public let file: RemoteFile
    public let parentDirectory: String

    public var id: String {
        ScanItemPathKey.normalize(file.path)
    }

    public var displayName: String {
        file.name
    }

    public init(file: RemoteFile, parentDirectory: String) {
        self.file = file
        self.parentDirectory = parentDirectory
    }
}

public struct ManualSyncDiffSummary: Sendable, Equatable {
    public let addedCount: Int
    public let removedCount: Int
    public let retainedMetadataCount: Int

    public init(addedCount: Int, removedCount: Int, retainedMetadataCount: Int) {
        self.addedCount = addedCount
        self.removedCount = removedCount
        self.retainedMetadataCount = retainedMetadataCount
    }

    public var hasChanges: Bool {
        addedCount > 0 || removedCount > 0
    }
}

public struct ManualSyncResult {
    public let insertedCount: Int
    public let updatedCount: Int
    public let removedCount: Int
    public let skippedMetadataCount: Int
    public let affectedItems: [MediaItem]
    public let metadataGroups: [LibraryMetadataGroup]
    public let thumbnailItemIDs: [PersistentIdentifier]
}

public enum ManualLibrarySyncService {
    public static func isEligible(connectionType: ConnectionType) -> Bool {
        connectionType.requiresManualDirectorySync
    }

    public static func defaultMergedShowTitle(from selections: [ManualSyncSelectionItem]) -> String {
        let folders = selections.filter { $0.file.isDirectory }
        if folders.count == 1, selections.count == 1 {
            return folders[0].file.name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    public static func moveVideo(
        in entries: inout [ManualSyncVideoEntry],
        from sourceIndex: Int,
        toHumanPosition position: Int
    ) {
        guard !entries.isEmpty, sourceIndex >= 0, sourceIndex < entries.count else { return }
        let clampedTarget = min(max(position - 1, 0), entries.count - 1)
        guard clampedTarget != sourceIndex else { return }
        let item = entries.remove(at: sourceIndex)
        entries.insert(item, at: clampedTarget)
    }

    public static func expandSelections(
        _ selections: [ManualSyncSelectionItem],
        service: RemoteFileService,
        maxDepth: Int = 8,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> [ManualSyncVideoEntry] {
        var result: [ManualSyncVideoEntry] = []
        var seenPaths: Set<String> = []
        var visitedDirs: Set<String> = []

        func appendVideo(_ file: RemoteFile, parent: String) {
            let key = ScanItemPathKey.normalize(file.path)
            if seenPaths.insert(key).inserted {
                result.append(ManualSyncVideoEntry(file: file, parentDirectory: parent))
            }
        }

        func walkDirectory(_ dirPath: String, depth: Int) async throws {
            let normalizedDir = ScanItemPathKey.normalize(dirPath)
            guard depth <= maxDepth, visitedDirs.insert(normalizedDir).inserted else { return }
            try Task.checkCancellation()
            onProgress?(dirPath)
            await RemoteRequestLimiter.shared.acquire(for: service.type)
            let children = try await service.listDirectory(path: dirPath)
            let sortedVideos = children
                .filter { !$0.isDirectory && $0.isVideo }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            for video in sortedVideos {
                appendVideo(video, parent: dirPath)
            }
            let sortedSubdirs = children
                .filter(\.isDirectory)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            for subdir in sortedSubdirs {
                try await walkDirectory(subdir.path, depth: depth + 1)
            }
        }

        for selection in selections {
            try Task.checkCancellation()
            if selection.file.isDirectory {
                try await walkDirectory(selection.file.path, depth: 0)
            } else if selection.file.isVideo {
                appendVideo(selection.file, parent: selection.parentDirectory)
            }
        }

        return result
    }

    @MainActor
    public static func existingManualShowItems(
        connectionId: UUID,
        showTitle: String,
        in context: ModelContext
    ) -> [MediaItem] {
        let targetSeriesId = ManualTVShowKey.make(showTitle: showTitle)
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> {
                $0.sourceConnectionId == connectionId
            }
        )
        let all = (try? context.fetch(descriptor)) ?? []
        return all.filter { item in
            guard !item.isDeleted, item.isInLibrary, item.mediaType == .tvEpisode else { return false }
            return item.seriesId == targetSeriesId
        }
    }

    @MainActor
    public static func diffSummaryIfExisting(
        connectionId: UUID,
        showTitle: String,
        orderedVideos: [ManualSyncVideoEntry],
        cachedRecordKeys: Set<String> = [],
        in context: ModelContext
    ) -> ManualSyncDiffSummary? {
        let existing = existingManualShowItems(
            connectionId: connectionId,
            showTitle: showTitle,
            in: context
        )
        guard !existing.isEmpty else { return nil }
        return makeDiffSummary(
            existing: existing,
            connectionId: connectionId,
            orderedVideos: orderedVideos,
            cachedRecordKeys: cachedRecordKeys
        )
    }

    @MainActor
    public static func diffSummary(
        connectionId: UUID,
        showTitle: String,
        orderedVideos: [ManualSyncVideoEntry],
        cachedRecordKeys: Set<String> = [],
        in context: ModelContext
    ) -> ManualSyncDiffSummary {
        let existing = existingManualShowItems(
            connectionId: connectionId,
            showTitle: showTitle,
            in: context
        )
        return makeDiffSummary(
            existing: existing,
            connectionId: connectionId,
            orderedVideos: orderedVideos,
            cachedRecordKeys: cachedRecordKeys
        )
    }

    @MainActor
    private static func makeDiffSummary(
        existing: [MediaItem],
        connectionId: UUID,
        orderedVideos: [ManualSyncVideoEntry],
        cachedRecordKeys: Set<String>
    ) -> ManualSyncDiffSummary {
        let existingKeys = Set(existing.compactMap { item in
            item.serverId.map { ScanItemPathKey.make(serverId: $0, connectionId: connectionId) }
        })
        let incomingKeys = Set(orderedVideos.map {
            ScanItemPathKey.make(serverId: $0.file.path, connectionId: connectionId)
        })
        let addedCount = incomingKeys.subtracting(existingKeys).count
        let removedCount = existingKeys.subtracting(incomingKeys).count
        let retainedCount = existing.filter { item in
            guard let serverId = item.serverId else { return false }
            let key = ScanItemPathKey.make(serverId: serverId, connectionId: connectionId)
            return incomingKeys.contains(key) &&
                LibraryMetadataEnricher.hasResolvedMetadata(for: item, cachedRecordKeys: cachedRecordKeys)
        }.count
        return ManualSyncDiffSummary(
            addedCount: addedCount,
            removedCount: removedCount,
            retainedMetadataCount: retainedCount
        )
    }

    @MainActor
    public static func syncAsMovies(
        connection: SavedConnection,
        service: RemoteFileService,
        videos: [ManualSyncVideoEntry],
        cachedRecordKeys: Set<String>,
        in context: ModelContext
    ) throws -> ManualSyncResult {
        let existingByKey = existingItemMap(connectionId: connection.id, in: context)
        var inserted = 0
        var updated = 0
        var skippedMetadata = 0
        var affected: [MediaItem] = []
        var itemsNeedingMetadata: [MediaItem] = []
        var thumbnailItems: [MediaItem] = []
        var seen: Set<String> = []
        var uniqueEntries: [ManualSyncVideoEntry] = []

        for entry in videos {
            let key = ScanItemPathKey.make(serverId: entry.file.path, connectionId: connection.id)
            if seen.insert(key).inserted {
                uniqueEntries.append(entry)
            }
        }

        var episodeNumbersByKey: [String: Int] = [:]
        var strictTVByDir: [String: StrictTVEpisodeDirectory] = [:]
        let groupedByDir = Dictionary(grouping: uniqueEntries) {
            ScanItemPathKey.normalize($0.parentDirectory)
        }
        for (normalizedDir, dirEntries) in groupedByDir {
            guard let sampleDir = dirEntries.first?.parentDirectory,
                  let strictTV = DirectorySemanticsParser.parseStrictTVShowEpisode(directoryPath: sampleDir) else {
                continue
            }
            strictTVByDir[normalizedDir] = strictTV
            var combinedByKey: [String: String] = [:]
            for (existingKey, existingItem) in existingByKey
            where existingItem.isInLibrary
                && existingItem.mediaType == .tvEpisode
                && existingItem.seriesId == nil
                && ScanItemPathKey.normalize(MediaItemFactory.parentDirectoryPath(for: existingItem.serverId ?? "")) == normalizedDir {
                let name = existingItem.originalFileName ?? existingItem.title
                if !MediaIdentificationPipeline.isIgnoredRelease(name) {
                    combinedByKey[existingKey] = name
                }
            }
            for entry in dirEntries where !MediaIdentificationPipeline.isIgnoredRelease(entry.file.name) {
                let key = ScanItemPathKey.make(serverId: entry.file.path, connectionId: connection.id)
                combinedByKey[key] = entry.file.name
            }
            let sorted = combinedByKey.sorted {
                let cmp = $0.value.localizedStandardCompare($1.value)
                return cmp == .orderedSame ? $0.key < $1.key : cmp == .orderedAscending
            }
            for (index, pair) in sorted.enumerated() {
                episodeNumbersByKey[pair.key] = index + 1
            }
        }

        for entry in uniqueEntries {
            let key = ScanItemPathKey.make(serverId: entry.file.path, connectionId: connection.id)
            let normalizedDir = ScanItemPathKey.normalize(entry.parentDirectory)
            let storageURL = PlaybackURLResolver.storageURL(for: entry.file, service: service)

            if let strictTV = strictTVByDir[normalizedDir] {
                guard let episodeNumber = episodeNumbersByKey[key] else { continue }
                let episodeLabel = LocalizedFormat.episodeLabel(episodeNumber)
                let episodeTitle = (entry.file.name as NSString).deletingPathExtension

                if let existing = existingByKey[key] {
                    let switchingShow = existing.mediaType != .tvEpisode
                        || existing.seriesId != nil
                        || existing.showTitle != strictTV.showTitle
                    if switchingShow {
                        Self.clearStaleMediaMetadata(from: existing, clearYear: false)
                    }
                    existing.isInLibrary = true
                    existing.fileURL = storageURL
                    existing.fileSize = entry.file.size
                    existing.remoteModifiedAt = entry.file.modifiedDate
                    existing.remoteContentVersion = entry.file.contentVersion
                    existing.originalFileName = entry.file.name
                    existing.serverId = entry.file.path
                    existing.sourceConnectionId = connection.id
                    existing.mediaType = .tvEpisode
                    existing.title = episodeLabel
                    existing.episodeTitle = episodeTitle
                    existing.showTitle = strictTV.showTitle
                    existing.seriesId = nil
                    existing.seasonNumber = strictTV.season
                    existing.episodeNumber = episodeNumber
                    existing.year = strictTV.year ?? (switchingShow ? nil : existing.year)
                    if existing.container == nil {
                        let ext = (entry.file.name as NSString).pathExtension
                        existing.container = ext.isEmpty ? nil : ext.lowercased()
                    }
                    updated += 1
                    affected.append(existing)
                    if LibraryMetadataEnricher.hasResolvedMetadata(for: existing, cachedRecordKeys: cachedRecordKeys) {
                        skippedMetadata += 1
                    } else {
                        itemsNeedingMetadata.append(existing)
                    }
                    if existing.posterURL == nil {
                        thumbnailItems.append(existing)
                    }
                } else {
                    let item = MediaItem(
                        title: episodeLabel,
                        fileURL: storageURL,
                        mediaType: .tvEpisode,
                        fileSize: entry.file.size
                    )
                    item.episodeTitle = episodeTitle
                    item.showTitle = strictTV.showTitle
                    item.seriesId = nil
                    item.seasonNumber = strictTV.season
                    item.episodeNumber = episodeNumber
                    item.year = strictTV.year
                    item.serverId = entry.file.path
                    item.sourceConnectionId = connection.id
                    item.originalFileName = entry.file.name
                    item.remoteModifiedAt = entry.file.modifiedDate
                    item.remoteContentVersion = entry.file.contentVersion
                    item.isInLibrary = true
                    let ext = (entry.file.name as NSString).pathExtension
                    item.container = ext.isEmpty ? nil : ext.lowercased()
                    context.insert(item)
                    inserted += 1
                    affected.append(item)
                    itemsNeedingMetadata.append(item)
                    thumbnailItems.append(item)
                }
                continue
            }

            let parsed = MediaIdentificationPipeline.identify(
                fileName: entry.file.name,
                directoryPath: entry.parentDirectory
            )
            let movieTitle = parsed?.title ?? (entry.file.name as NSString).deletingPathExtension

            if let existing = existingByKey[key] {
                existing.isInLibrary = true
                existing.fileURL = storageURL
                existing.fileSize = entry.file.size
                existing.remoteModifiedAt = entry.file.modifiedDate
                existing.remoteContentVersion = entry.file.contentVersion
                existing.originalFileName = entry.file.name
                existing.serverId = entry.file.path
                existing.sourceConnectionId = connection.id
                let wasTV = existing.mediaType != .movie || existing.seriesId != nil || existing.showTitle != nil
                existing.mediaType = .movie
                existing.seasonNumber = nil
                existing.episodeNumber = nil
                existing.showTitle = nil
                existing.seriesId = nil
                existing.episodeTitle = nil
                if wasTV {
                    existing.title = movieTitle
                    existing.year = parsed?.year
                    Self.clearStaleMediaMetadata(from: existing, clearYear: false)
                }
                if existing.container == nil {
                    let ext = (entry.file.name as NSString).pathExtension
                    existing.container = ext.isEmpty ? nil : ext.lowercased()
                }
                updated += 1
                affected.append(existing)
                if LibraryMetadataEnricher.hasResolvedMetadata(for: existing, cachedRecordKeys: cachedRecordKeys) {
                    skippedMetadata += 1
                } else {
                    itemsNeedingMetadata.append(existing)
                }
                if existing.posterURL == nil {
                    thumbnailItems.append(existing)
                }
            } else {
                let item = MediaItem(
                    title: movieTitle,
                    fileURL: storageURL,
                    mediaType: .movie,
                    fileSize: entry.file.size
                )
                item.year = parsed?.year
                item.serverId = entry.file.path
                item.sourceConnectionId = connection.id
                item.originalFileName = entry.file.name
                item.remoteModifiedAt = entry.file.modifiedDate
                item.remoteContentVersion = entry.file.contentVersion
                item.isInLibrary = true
                let ext = (entry.file.name as NSString).pathExtension
                item.container = ext.isEmpty ? nil : ext.lowercased()
                context.insert(item)
                inserted += 1
                affected.append(item)
                itemsNeedingMetadata.append(item)
                thumbnailItems.append(item)
            }
        }

        try context.save()
        let groups = LibraryMetadataEnricher.makeGroups(from: itemsNeedingMetadata)
        return ManualSyncResult(
            insertedCount: inserted,
            updatedCount: updated,
            removedCount: 0,
            skippedMetadataCount: skippedMetadata,
            affectedItems: affected,
            metadataGroups: groups,
            thumbnailItemIDs: thumbnailItems.map(\.persistentModelID)
        )
    }

    @MainActor
    public static func syncMergedTVShow(
        connection: SavedConnection,
        service: RemoteFileService,
        showTitle: String,
        orderedVideos: [ManualSyncVideoEntry],
        hasCachedShowMetadata: Bool,
        in context: ModelContext
    ) throws -> ManualSyncResult {
        let trimmedTitle = ManualTVShowKey.normalizedTitle(showTitle)
        let seriesId = ManualTVShowKey.make(showTitle: trimmedTitle)
        let existingByKey = existingItemMap(connectionId: connection.id, in: context)
        let previousEpisodes = existingManualShowItems(
            connectionId: connection.id,
            showTitle: trimmedTitle,
            in: context
        )

        var inserted = 0
        var updated = 0
        let seedEpisode = previousEpisodes.sorted(by: ScannedShowGrouping.episodeSortPredicate).first
        var affected: [MediaItem] = []
        var thumbnailItems: [MediaItem] = []
        var incomingKeys: Set<String> = []
        var orderedEntries: [ManualSyncVideoEntry] = []

        for entry in orderedVideos {
            let key = ScanItemPathKey.make(serverId: entry.file.path, connectionId: connection.id)
            if incomingKeys.insert(key).inserted {
                orderedEntries.append(entry)
            }
        }

        for (index, entry) in orderedEntries.enumerated() {
            let key = ScanItemPathKey.make(serverId: entry.file.path, connectionId: connection.id)
            let storageURL = PlaybackURLResolver.storageURL(for: entry.file, service: service)
            let episodeNumber = index + 1
            let fileName = entry.file.name

            if let existing = existingByKey[key] {
                let switchingToThisShow = existing.mediaType != .tvEpisode || existing.seriesId != seriesId
                if switchingToThisShow {
                    Self.clearStaleMediaMetadata(from: existing, clearYear: true)
                }
                existing.isInLibrary = true
                existing.title = fileName
                existing.episodeTitle = fileName
                existing.showTitle = trimmedTitle
                existing.seriesId = seriesId
                existing.mediaType = .tvEpisode
                existing.seasonNumber = 1
                existing.episodeNumber = episodeNumber
                existing.fileURL = storageURL
                existing.fileSize = entry.file.size
                existing.originalFileName = fileName
                existing.remoteModifiedAt = entry.file.modifiedDate
                existing.remoteContentVersion = entry.file.contentVersion
                existing.serverId = entry.file.path
                existing.sourceConnectionId = connection.id
                let ext = (fileName as NSString).pathExtension
                existing.container = ext.isEmpty ? nil : ext.lowercased()
                Self.copyShowMetadata(from: seedEpisode, to: existing)
                updated += 1
                affected.append(existing)
                if existing.posterURL == nil {
                    thumbnailItems.append(existing)
                }
            } else {
                let item = MediaItem(
                    title: fileName,
                    fileURL: storageURL,
                    mediaType: .tvEpisode,
                    fileSize: entry.file.size
                )
                item.episodeTitle = fileName
                item.showTitle = trimmedTitle
                item.seriesId = seriesId
                item.seasonNumber = 1
                item.episodeNumber = episodeNumber
                item.serverId = entry.file.path
                item.sourceConnectionId = connection.id
                item.originalFileName = fileName
                item.remoteModifiedAt = entry.file.modifiedDate
                item.remoteContentVersion = entry.file.contentVersion
                item.isInLibrary = true
                let ext = (fileName as NSString).pathExtension
                item.container = ext.isEmpty ? nil : ext.lowercased()
                Self.copyShowMetadata(from: seedEpisode, to: item)
                context.insert(item)
                inserted += 1
                affected.append(item)
                thumbnailItems.append(item)
            }
        }

        var removed = 0
        for oldEpisode in previousEpisodes {
            guard let oldServerId = oldEpisode.serverId else { continue }
            let key = ScanItemPathKey.make(serverId: oldServerId, connectionId: connection.id)
            if !incomingKeys.contains(key) {
                context.delete(oldEpisode)
                removed += 1
            }
        }

        try context.save()

        let shouldFetchShowMetadata = !affected.isEmpty && !hasCachedShowMetadata && !trimmedTitle.isEmpty
        let metadataGroups: [LibraryMetadataGroup]
        if shouldFetchShowMetadata {
            let showCacheKey = ManualTVShowKey.metadataCacheKey(
                connectionId: connection.id,
                showTitle: trimmedTitle
            )
            let target = LibraryMetadataTarget(
                title: trimmedTitle,
                year: nil,
                isTV: true,
                tmdbID: nil,
                cacheKey: showCacheKey,
                fallbackPosterURL: affected.first?.seriesPosterURL,
                fallbackBackdropURL: affected.first?.backdropURL
            )
            metadataGroups = [
                LibraryMetadataGroup(
                    target: target,
                    memberKeys: [showCacheKey],
                    itemIDs: affected.map(\.persistentModelID)
                )
            ]
        } else {
            metadataGroups = []
        }

        return ManualSyncResult(
            insertedCount: inserted,
            updatedCount: updated,
            removedCount: removed,
            skippedMetadataCount: hasCachedShowMetadata ? 1 : 0,
            affectedItems: affected,
            metadataGroups: metadataGroups,
            thumbnailItemIDs: thumbnailItems.map(\.persistentModelID)
        )
    }

    @MainActor
    public static func runPostSyncTasks(
        result: ManualSyncResult,
        modelContainer: ModelContainer,
        shouldEnrichMetadata: Bool = UserDefaults.standard.object(forKey: "metadata.autoDownload") as? Bool ?? true
    ) async {
        let groups = result.metadataGroups
        let thumbnailIDs = result.thumbnailItemIDs
        if shouldEnrichMetadata && !groups.isEmpty {
            await LibraryMetadataEnricher.shared.enrich(
                groups: groups,
                modelContainer: modelContainer
            )
        }
        guard !Task.isCancelled, !thumbnailIDs.isEmpty else { return }
        let mainContext = modelContainer.mainContext
        let liveItems = thumbnailIDs.compactMap { id -> MediaItem? in
            guard let item = mainContext.model(for: id) as? MediaItem,
                  !item.isDeleted,
                  item.isInLibrary,
                  item.posterURL == nil else {
                return nil
            }
            return item
        }
        if !liveItems.isEmpty {
            await VideoThumbnailQueue.shared.enqueue(items: liveItems, in: mainContext)
        }
    }

    @MainActor
    private static func clearStaleMediaMetadata(from item: MediaItem, clearYear: Bool) {
        item.overview = nil
        item.genres = []
        item.cast = []
        item.director = nil
        item.originCountry = []
        if clearYear {
            item.year = nil
        }
        item.tmdbID = nil
        item.rating = nil
        item.contentRating = nil
        item.seriesPosterURL = nil
        item.backdropURL = nil
        item.logoURL = nil
        if let posterURL = item.posterURL, !posterURL.isFileURL {
            item.posterURL = nil
        }
    }

    @MainActor
    private static func copyShowMetadata(from source: MediaItem?, to target: MediaItem) {
        guard let source, source.id != target.id else { return }
        if target.seriesPosterURL == nil { target.seriesPosterURL = source.seriesPosterURL }
        if target.backdropURL == nil { target.backdropURL = source.backdropURL }
        if target.logoURL == nil { target.logoURL = source.logoURL }
        if target.overview == nil { target.overview = source.overview }
        if target.genres.isEmpty { target.genres = source.genres }
        if target.cast.isEmpty { target.cast = source.cast }
        if target.originCountry.isEmpty { target.originCountry = source.originCountry }
        if target.director == nil { target.director = source.director }
        if target.year == nil { target.year = source.year }
        if target.tmdbID == nil { target.tmdbID = source.tmdbID }
    }

    @MainActor
    private static func existingItemMap(
        connectionId: UUID,
        in context: ModelContext
    ) -> [String: MediaItem] {
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> {
                $0.sourceConnectionId == connectionId && $0.serverId != nil
            }
        )
        let items = (try? context.fetch(descriptor)) ?? []
        var map: [String: MediaItem] = [:]
        map.reserveCapacity(items.count)
        for item in items where !item.isDeleted {
            if let serverId = item.serverId {
                let key = ScanItemPathKey.make(serverId: serverId, connectionId: connectionId)
                map[key] = item
            }
        }
        return map
    }
}
