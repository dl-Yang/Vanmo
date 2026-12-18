import Foundation
import VanmoCore

struct MacHomeCollectionCacheSnapshot: Codable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let savedAt: Date
    let connections: [MacHomeConnectionCache]

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        savedAt: Date = Date(),
        connections: [MacHomeConnectionCache]
    ) {
        self.schemaVersion = schemaVersion
        self.savedAt = savedAt
        self.connections = connections
    }
}

struct MacHomeConnectionCache: Codable, Sendable {
    let connectionId: UUID
    let connectionName: String
    let folders: [MacHomeFolderCache]
}

struct MacHomeFolderCache: Codable, Sendable {
    let id: String
    let name: String
    let collectionType: EmbyCollectionType
    let posterURL: URL?
    let totalCount: Int?
    let preview: [MacHomePreviewItemCache]
}

struct MacHomePreviewItemCache: Codable, Sendable {
    let serverId: String?
    let title: String
    let showTitle: String?
    let seasonNumber: Int?
    let episodeNumber: Int?
    let mediaType: String
    let posterURL: URL?
    let backdropURL: URL?
    let year: Int?
    let rating: Double?
    let lastPlaybackPosition: TimeInterval
    let duration: TimeInterval
    let streamURL: URL
    /// 服务端 DateCreated；缺失时（旧缓存）保持数组原有顺序，不再按 addedAt 重排。
    let addedAt: Date?

    init(
        serverId: String?,
        title: String,
        showTitle: String?,
        seasonNumber: Int?,
        episodeNumber: Int?,
        mediaType: String,
        posterURL: URL?,
        backdropURL: URL? = nil,
        year: Int?,
        rating: Double?,
        lastPlaybackPosition: TimeInterval,
        duration: TimeInterval,
        streamURL: URL,
        addedAt: Date?
    ) {
        self.serverId = serverId
        self.title = title
        self.showTitle = showTitle
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.mediaType = mediaType
        self.posterURL = posterURL
        self.backdropURL = backdropURL
        self.year = year
        self.rating = rating
        self.lastPlaybackPosition = lastPlaybackPosition
        self.duration = duration
        self.streamURL = streamURL
        self.addedAt = addedAt
    }
}

actor MacHomeCollectionCache {
    static let shared = MacHomeCollectionCache()

    private let cacheDirectoryName = "Vanmo"
    private let cacheFileName = "mac_home_collection_cache.json"

    func load() -> MacHomeCollectionCacheSnapshot? {
        do {
            let url = try cacheURL(createDirectoryIfNeeded: false)
            guard FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }

            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let snapshot = try decoder.decode(MacHomeCollectionCacheSnapshot.self, from: data)
            guard snapshot.schemaVersion == MacHomeCollectionCacheSnapshot.currentSchemaVersion else {
                return nil
            }
            return snapshot
        } catch {
            VanmoLogger.library.error("[MacHomeCollectionCache] load failed: \(error.localizedDescription)")
            return nil
        }
    }

    func save(_ snapshot: MacHomeCollectionCacheSnapshot) {
        do {
            let url = try cacheURL(createDirectoryIfNeeded: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: [.atomic])
        } catch {
            VanmoLogger.library.error("[MacHomeCollectionCache] save failed: \(error.localizedDescription)")
        }
    }

    func clear() {
        do {
            let url = try cacheURL(createDirectoryIfNeeded: false)
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            try FileManager.default.removeItem(at: url)
        } catch {
            VanmoLogger.library.error("[MacHomeCollectionCache] clear failed: \(error.localizedDescription)")
        }
    }

    func removeConnection(_ connectionId: UUID) {
        guard let snapshot = load() else { return }
        let remainingConnections = snapshot.connections.filter { $0.connectionId != connectionId }
        guard remainingConnections.count != snapshot.connections.count else { return }

        if remainingConnections.isEmpty {
            clear()
        } else {
            save(MacHomeCollectionCacheSnapshot(connections: remainingConnections))
        }
    }

    private func cacheURL(createDirectoryIfNeeded: Bool) throws -> URL {
        guard let applicationSupportURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw MacHomeCollectionCacheError.applicationSupportDirectoryUnavailable
        }

        let directoryURL = applicationSupportURL.appendingPathComponent(cacheDirectoryName, isDirectory: true)
        if createDirectoryIfNeeded {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
        }
        return directoryURL.appendingPathComponent(cacheFileName)
    }
}

private enum MacHomeCollectionCacheError: LocalizedError {
    case applicationSupportDirectoryUnavailable

    var errorDescription: String? {
        switch self {
        case .applicationSupportDirectoryUnavailable:
            return "Application Support directory is unavailable"
        }
    }
}
