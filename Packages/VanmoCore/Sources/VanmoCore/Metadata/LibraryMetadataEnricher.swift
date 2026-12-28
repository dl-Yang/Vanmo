import Foundation
import SwiftData

public struct LibraryMetadataTarget: Sendable {
    public let title: String
    public let year: Int?
    public let isTV: Bool
    public let tmdbID: Int?
    public let cacheKey: MetadataCacheKey
    public let fallbackPosterURL: URL?
    public let fallbackBackdropURL: URL?

    public init(
        title: String,
        year: Int?,
        isTV: Bool,
        tmdbID: Int?,
        cacheKey: MetadataCacheKey,
        fallbackPosterURL: URL?,
        fallbackBackdropURL: URL?
    ) {
        self.title = title
        self.year = year
        self.isTV = isTV
        self.tmdbID = tmdbID
        self.cacheKey = cacheKey
        self.fallbackPosterURL = fallbackPosterURL
        self.fallbackBackdropURL = fallbackBackdropURL
    }

    @MainActor
    public static func from(item: MediaItem) -> LibraryMetadataTarget {
        let isTV = item.mediaType == .tvShow || item.mediaType == .tvEpisode
        let lookupTitle = isTV ? (item.showTitle ?? item.title) : item.title
        return LibraryMetadataTarget(
            title: lookupTitle,
            year: item.year,
            isTV: isTV,
            tmdbID: item.tmdbID,
            cacheKey: MetadataCacheKey.from(item),
            fallbackPosterURL: item.posterURL,
            fallbackBackdropURL: item.backdropURL
        )
    }
}

public struct LibraryMetadataGroup: Sendable {
    public let target: LibraryMetadataTarget
    public let memberKeys: [MetadataCacheKey]
    public let itemIDs: [PersistentIdentifier]

    public init(
        target: LibraryMetadataTarget,
        memberKeys: [MetadataCacheKey],
        itemIDs: [PersistentIdentifier]
    ) {
        self.target = target
        self.memberKeys = memberKeys
        self.itemIDs = itemIDs
    }
}

public enum LibraryMetadataBuildOutcome: Sendable {
    case found(MetadataCacheRecord)
    case notFound
    case failed(any Error)
}

public actor LibraryMetadataEnricher {
    public static let shared = LibraryMetadataEnricher()

    private let wikidata: WikidataClient
    private let fanart: FanartClient
    private let cache: MetadataCache
    private let maxConcurrentItems = 2

    public init(
        wikidata: WikidataClient = WikidataClient(),
        fanart: FanartClient = FanartClient(),
        cache: MetadataCache = .shared
    ) {
        self.wikidata = wikidata
        self.fanart = fanart
        self.cache = cache
    }

    @MainActor
    public static func makeGroups(from items: [MediaItem]) -> [LibraryMetadataGroup] {
        var buckets: [String: (target: LibraryMetadataTarget, keys: [MetadataCacheKey], seenKeys: Set<String>, ids: [PersistentIdentifier])] = [:]
        var order: [String] = []
        for item in items where !item.isDeleted && item.isInLibrary && !ManualTVShowKey.isManualEpisode(item) {
            let target = LibraryMetadataTarget.from(item: item)
            let groupKey: String
            if target.isTV {
                groupKey = "tv::\(item.sourceConnectionId?.uuidString ?? "local")::\(target.title.lowercased())::\(target.year ?? 0)"
            } else {
                groupKey = "movie::\(item.id.uuidString)"
            }
            if var existing = buckets[groupKey] {
                if existing.seenKeys.insert(target.cacheKey.cacheKey).inserted {
                    existing.keys.append(target.cacheKey)
                }
                existing.ids.append(item.persistentModelID)
                buckets[groupKey] = existing
            } else {
                buckets[groupKey] = (target, [target.cacheKey], [target.cacheKey.cacheKey], [item.persistentModelID])
                order.append(groupKey)
            }
        }
        return order.compactMap { key in
            buckets[key].map {
                LibraryMetadataGroup(
                    target: $0.target,
                    memberKeys: $0.keys,
                    itemIDs: $0.ids
                )
            }
        }
    }

    public func buildRecord(
        for target: LibraryMetadataTarget,
        projectAPIKey: String? = FanartCredentialStore.projectAPIKey,
        personalAPIKey: String? = FanartCredentialStore.personalAPIKey
    ) async throws -> MetadataCacheRecord? {
        switch try await buildOutcome(
            for: target,
            projectAPIKey: projectAPIKey,
            personalAPIKey: personalAPIKey
        ) {
        case .found(let record):
            return record
        case .notFound:
            return nil
        case .failed(let error):
            throw error
        }
    }

    public func buildOutcome(
        for target: LibraryMetadataTarget,
        projectAPIKey: String? = FanartCredentialStore.projectAPIKey,
        personalAPIKey: String? = FanartCredentialStore.personalAPIKey
    ) async throws -> LibraryMetadataBuildOutcome {
        let trimmedTitle = target.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.isEmpty && target.tmdbID == nil {
            VanmoLogger.metadata.info("[MetadataFlow] skipEmptyTitle isTV=\(target.isTV, privacy: .public)")
            return .failed(MetadataRefreshError.notFound)
        }
        let hasProjectKey = projectAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasPersonalKey = personalAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        VanmoLogger.metadata.info("[MetadataFlow] start title=\(target.title, privacy: .public) year=\(target.year.map(String.init) ?? "nil", privacy: .public) isTV=\(target.isTV, privacy: .public) tmdbID=\(target.tmdbID.map(String.init) ?? "nil", privacy: .public) hasProjectKey=\(hasProjectKey, privacy: .public) hasPersonalKey=\(hasPersonalKey, privacy: .public)")

        let wiki: WikidataMediaMetadata?
        var wikidataError: (any Error)?
        do {
            wiki = try await wikidata.fetchMetadata(
                title: target.title,
                year: target.year,
                isTV: target.isTV,
                tmdbID: target.tmdbID
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            VanmoLogger.metadata.error("[MetadataFlow] wikidataError title=\(target.title, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            wiki = nil
            wikidataError = error
        }

        try Task.checkCancellation()

        let artworkOutcome = try await fetchArtworkOutcome(
            target: target,
            wiki: wiki,
            projectAPIKey: projectAPIKey,
            personalAPIKey: personalAPIKey
        )
        let artwork: FanartArtwork?
        var fanartError: (any Error)?
        var skippedMissingKey = false
        switch artworkOutcome {
        case .found(let value):
            artwork = value
        case .notFound:
            artwork = nil
        case .skippedMissingKey:
            artwork = nil
            skippedMissingKey = true
        case .failed(let error):
            artwork = nil
            fanartError = error
        }

        guard wiki != nil || artwork != nil else {
            if let error = wikidataError ?? fanartError {
                VanmoLogger.metadata.error("[MetadataFlow] lookupError title=\(target.title, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                return .failed(error)
            }
            if skippedMissingKey {
                VanmoLogger.metadata.info("[MetadataFlow] lookupIncomplete title=\(target.title, privacy: .public) reason=missingFanartKey")
                return .failed(NetworkError.authenticationFailed)
            }
            VanmoLogger.metadata.info("[MetadataFlow] noData title=\(target.title, privacy: .public) wikiHit=false fanartHit=false")
            return .notFound
        }

        let castMembers = resolveCastMembers(from: wiki?.cast ?? [])
        let remoteFallbackBackdrop = target.fallbackBackdropURL.flatMap { $0.isFileURL ? nil : $0 }
        let resolvedBackdrops: [URL]
        if let urls = artwork?.backdropURLs, !urls.isEmpty {
            resolvedBackdrops = urls
        } else {
            resolvedBackdrops = remoteFallbackBackdrop.map { [$0] } ?? []
        }
        let remoteFallbackPoster = target.fallbackPosterURL.flatMap { $0.isFileURL ? nil : $0 }

        return .found(MetadataCacheRecord(
            key: target.cacheKey,
            title: wiki?.title ?? target.title,
            originalTitle: wiki?.originalTitle,
            year: wiki?.year ?? target.year,
            overview: wiki?.overview,
            rating: nil,
            contentRating: nil,
            genres: wiki?.genres ?? [],
            director: wiki?.director,
            cast: castMembers.map(\.name),
            castMembers: castMembers,
            originCountry: wiki?.originCountries ?? [],
            tmdbID: wiki?.tmdbID ?? target.tmdbID,
            logoLocalPath: nil,
            backdropLocalPath: nil,
            logoRemoteURL: artwork?.logoURL,
            backdropRemoteURL: resolvedBackdrops.first,
            backdropRemoteURLs: resolvedBackdrops,
            posterRemoteURL: artwork?.posterURL ?? remoteFallbackPoster,
            episodes: [],
            fetchedAt: Date(),
            source: .fanart
        ))
    }

    public func enrich(
        groups: [LibraryMetadataGroup],
        modelContainer: ModelContainer
    ) async {
        guard !groups.isEmpty else { return }
        let projectKey = FanartCredentialStore.projectAPIKey
        let personalKey = FanartCredentialStore.personalAPIKey
        VanmoLogger.metadata.info("[MetadataFlow] batchStart groups=\(groups.count, privacy: .public) hasProjectKey=\(projectKey != nil, privacy: .public) hasPersonalKey=\(personalKey != nil, privacy: .public)")

        await withTaskGroup(of: Void.self) { group in
            var iterator = groups.makeIterator()
            var active = 0

            func scheduleNext() {
                while active < maxConcurrentItems, !Task.isCancelled, let entry = iterator.next() {
                    active += 1
                    group.addTask {
                        await self.enrichEntry(
                            entry,
                            projectAPIKey: projectKey,
                            personalAPIKey: personalKey,
                            modelContainer: modelContainer
                        )
                    }
                }
            }

            scheduleNext()
            while active > 0 {
                await group.next()
                active -= 1
                scheduleNext()
            }
        }
    }

    private func enrichEntry(
        _ entry: LibraryMetadataGroup,
        projectAPIKey: String?,
        personalAPIKey: String?,
        modelContainer: ModelContainer
    ) async {
        do {
            try Task.checkCancellation()
            let outcome = try await buildOutcome(
                for: entry.target,
                projectAPIKey: projectAPIKey,
                personalAPIKey: personalAPIKey
            )
            let draft: MetadataCacheRecord
            switch outcome {
            case .found(let record):
                draft = record
            case .notFound:
                for memberKey in entry.memberKeys {
                    do {
                        try await cache.markNotFound(for: memberKey)
                    } catch {
                        VanmoLogger.metadata.error("[MetadataFlow] markNotFoundFailed title=\(entry.target.title, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                    }
                }
                VanmoLogger.metadata.info("[MetadataFlow] markNotFound title=\(entry.target.title, privacy: .public) keys=\(entry.memberKeys.count, privacy: .public)")
                return
            case .failed(let error):
                VanmoLogger.metadata.error("[MetadataFlow] transientFail title=\(entry.target.title, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                return
            }

            var storedPrimary: MetadataCacheRecord?
            for memberKey in entry.memberKeys {
                let recordForKey = MetadataCacheRecord(
                    key: memberKey,
                    title: draft.title,
                    originalTitle: draft.originalTitle,
                    year: draft.year,
                    overview: draft.overview,
                    rating: draft.rating,
                    contentRating: draft.contentRating,
                    genres: draft.genres,
                    director: draft.director,
                    cast: draft.cast,
                    castMembers: draft.castMembers,
                    originCountry: draft.originCountry,
                    tmdbID: draft.tmdbID,
                    logoLocalPath: nil,
                    backdropLocalPath: nil,
                    logoRemoteURL: draft.logoRemoteURL,
                    backdropRemoteURL: draft.backdropRemoteURL,
                    backdropRemoteURLs: draft.backdropRemoteURLs,
                    posterRemoteURL: draft.posterRemoteURL,
                    episodes: [],
                    fetchedAt: draft.fetchedAt,
                    source: draft.source
                )
                let stored = try await cache.store(recordForKey)
                if storedPrimary == nil {
                    storedPrimary = stored
                    await cache.scheduleImageCaching(for: stored)
                }
            }

            guard let stored = storedPrimary else { return }
            await Self.apply(record: stored, to: entry.itemIDs, modelContainer: modelContainer)
            VanmoLogger.metadata.info(
                "[MetadataFlow] enriched title=\(entry.target.title, privacy: .public) keys=\(entry.memberKeys.count, privacy: .public) hasPoster=\(stored.posterRemoteURL != nil, privacy: .public) hasLogo=\(stored.logoRemoteURL != nil, privacy: .public) backdrops=\(stored.backdropRemoteURLs.count, privacy: .public) cast=\(stored.castMembers.count, privacy: .public)"
            )
        } catch is CancellationError {
            return
        } catch {
            VanmoLogger.metadata.error(
                "[MetadataFlow] failed title=\(entry.target.title, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private enum ArtworkFetchOutcome: Sendable {
        case found(FanartArtwork)
        case notFound
        case skippedMissingKey
        case failed(any Error)
    }

    private func fetchArtworkOutcome(
        target: LibraryMetadataTarget,
        wiki: WikidataMediaMetadata?,
        projectAPIKey: String?,
        personalAPIKey: String?
    ) async throws -> ArtworkFetchOutcome {
        var lookups: [(id: String, source: FanartIDSource)] = []
        if target.isTV {
            if let tvdbID = wiki?.tvdbID {
                lookups.append((String(tvdbID), .tvdb))
            }
            if let tmdbID = wiki?.tmdbID ?? target.tmdbID {
                lookups.append((String(tmdbID), .tmdb))
            }
            if let imdbID = wiki?.imdbID {
                lookups.append((imdbID, .imdb))
            }
            if let qid = wiki?.qid {
                lookups.append((qid, .wikidata))
            }
        } else {
            if let tmdbID = wiki?.tmdbID ?? target.tmdbID {
                lookups.append((String(tmdbID), .tmdb))
            }
            if let imdbID = wiki?.imdbID {
                lookups.append((imdbID, .imdb))
            }
            if let qid = wiki?.qid {
                lookups.append((qid, .wikidata))
            }
        }

        let hasProjectKey = projectAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasPersonalKey = personalAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        guard hasProjectKey || hasPersonalKey else {
            VanmoLogger.metadata.info("[MetadataFlow][Fanart] skipArtwork title=\(target.title, privacy: .public) reason=noAPIKey")
            return lookups.isEmpty ? .notFound : .skippedMissingKey
        }

        var lastError: (any Error)?
        for lookup in lookups {
            try Task.checkCancellation()
            do {
                let artwork = target.isTV
                    ? try await fanart.fetchTVArtwork(
                        id: lookup.id,
                        source: lookup.source,
                        projectAPIKey: projectAPIKey,
                        personalAPIKey: personalAPIKey
                    )
                    : try await fanart.fetchMovieArtwork(
                        id: lookup.id,
                        source: lookup.source,
                        projectAPIKey: projectAPIKey,
                        personalAPIKey: personalAPIKey
                    )
                if let artwork, !artwork.isEmpty {
                    VanmoLogger.metadata.info("[MetadataFlow] fanartArtworkHit title=\(target.title, privacy: .public) source=\(lookup.source.rawValue, privacy: .public) id=\(lookup.id, privacy: .public)")
                    return .found(artwork)
                }
                VanmoLogger.metadata.info("[MetadataFlow] fanartArtworkMiss title=\(target.title, privacy: .public) source=\(lookup.source.rawValue, privacy: .public) id=\(lookup.id, privacy: .public)")
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch NetworkError.authenticationFailed {
                VanmoLogger.metadata.error("[MetadataFlow] fanartAuthFailed title=\(target.title, privacy: .public) source=\(lookup.source.rawValue, privacy: .public)")
                return .failed(NetworkError.authenticationFailed)
            } catch {
                VanmoLogger.metadata.error("[MetadataFlow] fanartArtworkError title=\(target.title, privacy: .public) source=\(lookup.source.rawValue, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                lastError = error
                continue
            }
        }
        if let lastError {
            return .failed(lastError)
        }
        return .notFound
    }

    private func resolveCastMembers(from credits: [WikidataCastCredit]) -> [CachedCastMember] {
        credits.map { credit in
            let portraitSource = credit.imageURL != nil ? "wikidata_p18" : "none"
            VanmoLogger.metadata.info("[MetadataFlow] castPortrait name=\(credit.name, privacy: .public) source=\(portraitSource, privacy: .public)")
            return CachedCastMember(
                id: credit.qid,
                name: credit.name,
                role: credit.role,
                profileLocalPath: nil,
                profileRemoteURL: credit.imageURL
            )
        }
    }

    public static func hasResolvedMetadata(
        for item: MediaItem,
        cachedRecordKeys: Set<String>
    ) -> Bool {
        if cachedRecordKeys.contains(MetadataCacheKey.from(item).cacheKey) {
            return true
        }
        if item.tmdbID != nil {
            return true
        }
        if let overview = item.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
            return true
        }
        if !item.genres.isEmpty || !item.cast.isEmpty || !item.originCountry.isEmpty {
            return true
        }
        if let director = item.director?.trimmingCharacters(in: .whitespacesAndNewlines), !director.isEmpty {
            return true
        }
        let remoteURLs = [item.posterURL, item.seriesPosterURL, item.backdropURL, item.logoURL]
        if remoteURLs.contains(where: { url in
            guard let url else { return false }
            return !url.isFileURL
        }) {
            return true
        }
        return false
    }

    @MainActor
    public static func apply(record: MetadataCacheRecord, to item: MediaItem) {
        guard let itemContext = item.modelContext else {
            return
        }
        guard applyChanges(record: record, to: item) else {
            return
        }
        do {
            try itemContext.save()
        } catch {
            VanmoLogger.metadata.error("[MetadataFlow] applySaveFailed title=\(item.title, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
        }
    }

    @MainActor
    private static func apply(
        record: MetadataCacheRecord,
        to itemIDs: [PersistentIdentifier],
        modelContainer: ModelContainer
    ) {
        let context = modelContainer.mainContext
        var changed = false
        for id in itemIDs {
            guard let item = context.model(for: id) as? MediaItem else {
                continue
            }
            if applyChanges(record: record, to: item) {
                changed = true
            }
        }
        if changed {
            do {
                try context.save()
            } catch {
                VanmoLogger.metadata.error("[MetadataFlow] batchApplySaveFailed error=\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    @MainActor
    private static func applyChanges(record: MetadataCacheRecord, to item: MediaItem) -> Bool {
        guard !item.isDeleted, item.modelContext != nil else {
            return false
        }
        var changed = false
        if let overview = record.overview, !overview.isEmpty, item.overview != overview {
            item.overview = overview
            changed = true
        }
        if let year = record.year, item.year == nil {
            item.year = year
            changed = true
        }
        if !record.genres.isEmpty, item.genres != record.genres {
            item.genres = record.genres
            changed = true
        }
        if !record.originCountry.isEmpty, item.originCountry != record.originCountry {
            item.originCountry = record.originCountry
            changed = true
        }
        if let director = record.director, !director.isEmpty, item.director != director {
            item.director = director
            changed = true
        }
        if !record.cast.isEmpty, item.cast != record.cast {
            item.cast = record.cast
            changed = true
        }
        if let tmdbID = record.tmdbID, item.tmdbID == nil {
            item.tmdbID = tmdbID
            changed = true
        }
        if let poster = record.posterRemoteURL {
            if item.mediaType == .tvEpisode {
                if item.seriesPosterURL != poster {
                    item.seriesPosterURL = poster
                    changed = true
                }
                if !ManualTVShowKey.isManualSeriesId(item.seriesId), item.posterURL == nil {
                    item.posterURL = poster
                    changed = true
                }
            } else if item.posterURL != poster {
                item.posterURL = poster
                changed = true
            }
        }
        if let logo = record.logoRemoteURL, item.logoURL != logo {
            item.logoURL = logo
            changed = true
        }
        if let backdrop = record.backdropRemoteURL ?? record.backdropRemoteURLs.first, item.backdropURL != backdrop {
            item.backdropURL = backdrop
            changed = true
        }
        return changed
    }
}
