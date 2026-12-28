import Foundation
import SwiftData
import XCTest
@testable import VanmoCore

private final class StubManualSyncFileService: RemoteFileService, @unchecked Sendable {
    let type: ConnectionType
    var isConnected: Bool = true
    var directories: [String: [RemoteFile]]

    init(type: ConnectionType = .webdav, directories: [String: [RemoteFile]] = [:]) {
        self.type = type
        self.directories = directories
    }

    func connect(config: ConnectionConfig) async throws {}
    func disconnect() async {}
    func listDirectory(path: String) async throws -> [RemoteFile] {
        directories[path] ?? []
    }
    func streamURL(for file: RemoteFile) async throws -> URL {
        URL(string: "https://example.com\(file.path)")!
    }
    func download(file: RemoteFile, to destination: URL, progress: @escaping (Double) -> Void) async throws {}
}

@MainActor
final class ManualLibrarySyncTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: MediaItem.self,
            SavedConnection.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    func testDefaultMergedShowTitleUsesSingleFolderNameOnly() {
        let folder = ManualSyncSelectionItem(
            file: RemoteFile(name: "进击的巨人", path: "/anime/进击的巨人", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
            parentDirectory: "/anime"
        )
        let video = ManualSyncSelectionItem(
            file: RemoteFile(name: "ep1.mkv", path: "/anime/ep1.mkv", size: 100, isDirectory: false, modifiedDate: nil, type: .video),
            parentDirectory: "/anime"
        )
        let folder2 = ManualSyncSelectionItem(
            file: RemoteFile(name: "第二季", path: "/anime/第二季", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
            parentDirectory: "/anime"
        )

        XCTAssertEqual(ManualLibrarySyncService.defaultMergedShowTitle(from: [folder]), "进击的巨人")
        XCTAssertEqual(ManualLibrarySyncService.defaultMergedShowTitle(from: [video]), "")
        XCTAssertEqual(ManualLibrarySyncService.defaultMergedShowTitle(from: [folder, video]), "")
        XCTAssertEqual(ManualLibrarySyncService.defaultMergedShowTitle(from: [folder, folder2]), "")
    }

    func testMoveVideoReordersToOneBasedPosition() {
        let files = (1...4).map { idx in
            ManualSyncVideoEntry(
                file: RemoteFile(name: "ep\(idx).mkv", path: "/s/ep\(idx).mkv", size: 10, isDirectory: false, modifiedDate: nil, type: .video),
                parentDirectory: "/s"
            )
        }
        var entries = files
        ManualLibrarySyncService.moveVideo(in: &entries, from: 1, toHumanPosition: 4)
        XCTAssertEqual(entries.map(\.displayName), ["ep1.mkv", "ep3.mkv", "ep4.mkv", "ep2.mkv"])

        ManualLibrarySyncService.moveVideo(in: &entries, from: 3, toHumanPosition: 1)
        XCTAssertEqual(entries.map(\.displayName), ["ep2.mkv", "ep1.mkv", "ep3.mkv", "ep4.mkv"])
    }

    func testSyncAsMoviesNeverAutoClustersEpisodesAndSkipsExistingMetadata() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let conn = SavedConnection(name: "Drive", type: .webdav, host: "example.com")
        context.insert(conn)

        let existingMovie = MediaItem(
            title: "Already Enriched",
            fileURL: URL(string: "vanmo://playback/webdav/show/ep01.mkv")!,
            mediaType: .movie,
            fileSize: 100
        )
        existingMovie.sourceConnectionId = conn.id
        existingMovie.serverId = "/show/ep01.mkv"
        existingMovie.overview = "Cached synopsis"
        context.insert(existingMovie)
        try context.save()

        let entries = [
            ManualSyncVideoEntry(
                file: RemoteFile(name: "咒术回战第01集.mkv", path: "/show/ep01.mkv", size: 100, isDirectory: false, modifiedDate: nil, type: .video),
                parentDirectory: "/show"
            ),
            ManualSyncVideoEntry(
                file: RemoteFile(name: "咒术回战第02集.mkv", path: "/show/ep02.mkv", size: 120, isDirectory: false, modifiedDate: nil, type: .video),
                parentDirectory: "/show"
            )
        ]

        let result = try ManualLibrarySyncService.syncAsMovies(
            connection: conn,
            service: StubManualSyncFileService(),
            videos: entries,
            cachedRecordKeys: [],
            in: context
        )

        XCTAssertEqual(result.insertedCount, 1)
        XCTAssertEqual(result.updatedCount, 1)
        XCTAssertEqual(result.skippedMetadataCount, 1)
        XCTAssertEqual(result.metadataGroups.count, 1)
        XCTAssertTrue(result.affectedItems.allSatisfy { $0.mediaType == .movie && $0.seasonNumber == nil && $0.showTitle == nil })
    }

    func testMergeCrossFolderEpisodesGroupsIntoSingleSeasonOneShowAndReplacesOnRescan() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let conn = SavedConnection(name: "Baidu", type: .baiduNetdisk, host: "pan.baidu.com")
        context.insert(conn)

        let v1 = ManualSyncVideoEntry(
            file: RemoteFile(name: "First.mkv", path: "/folderA/First.mkv", size: 100, isDirectory: false, modifiedDate: nil, type: .video),
            parentDirectory: "/folderA"
        )
        let v2 = ManualSyncVideoEntry(
            file: RemoteFile(name: "Second.mkv", path: "/folderB/Second.mkv", size: 200, isDirectory: false, modifiedDate: nil, type: .video),
            parentDirectory: "/folderB"
        )
        let v3 = ManualSyncVideoEntry(
            file: RemoteFile(name: "Third.mkv", path: "/folderC/Third.mkv", size: 300, isDirectory: false, modifiedDate: nil, type: .video),
            parentDirectory: "/folderC"
        )

        let service = StubManualSyncFileService(type: .baiduNetdisk)
        let first = try ManualLibrarySyncService.syncMergedTVShow(
            connection: conn,
            service: service,
            showTitle: "My Merged Show",
            orderedVideos: [v2, v1],
            hasCachedShowMetadata: false,
            in: context
        )

        XCTAssertEqual(first.insertedCount, 2)
        XCTAssertEqual(first.metadataGroups.count, 1)
        XCTAssertEqual(first.metadataGroups.first?.target.title, "My Merged Show")
        XCTAssertTrue(first.metadataGroups.first?.target.isTV == true)
        XCTAssertTrue(LibraryMetadataEnricher.makeGroups(from: first.affectedItems).isEmpty)

        // Apply show metadata and verify episode posterURL stays untouched
        let ep1Thumb = URL(fileURLWithPath: "/tmp/thumb1.jpg")
        let ep1 = first.affectedItems.first { $0.serverId == "/folderB/Second.mkv" }!
        ep1.posterURL = ep1Thumb
        let remoteShowPoster = URL(string: "https://assets.fanart.tv/show-poster.jpg")!
        let record = MetadataCacheRecord(
            key: ManualTVShowKey.metadataCacheKey(connectionId: conn.id, showTitle: "My Merged Show"),
            title: "My Merged Show",
            overview: "Official overview",
            posterRemoteURL: remoteShowPoster,
            fetchedAt: Date(),
            source: .fanart
        )
        LibraryMetadataEnricher.apply(record: record, to: ep1)
        XCTAssertEqual(ep1.posterURL, ep1Thumb)
        XCTAssertEqual(ep1.seriesPosterURL, remoteShowPoster)

        // Grouping across different folders merges into a single show
        let summaries = ScannedShowGrouping.summaries(from: first.affectedItems)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries.first?.episodeCount, 2)
        XCTAssertEqual(summaries.first?.posterURL, remoteShowPoster)
        let preview = ScannedShowGrouping.previewItems(from: first.affectedItems).first!
        XCTAssertEqual(preview.serverId, ManualTVShowKey.make(showTitle: "My Merged Show"))
        XCTAssertEqual(preview.fileURL.scheme, "vanmo")
        XCTAssertEqual(preview.seriesPosterURL, remoteShowPoster)

        // Switching an enriched movie into a merged show clears stale movie metadata
        let staleMovie = MediaItem(
            title: "Stale Movie",
            fileURL: URL(string: "vanmo://playback/baiduNetdisk/folderD/stale.mkv")!,
            mediaType: .movie,
            fileSize: 500
        )
        staleMovie.sourceConnectionId = conn.id
        staleMovie.serverId = "/folderD/stale.mkv"
        staleMovie.overview = "Old movie overview"
        staleMovie.year = 1999
        staleMovie.tmdbID = 12345
        staleMovie.posterURL = URL(string: "https://assets.fanart.tv/old-movie.jpg")!
        context.insert(staleMovie)
        try context.save()

        let vStale = ManualSyncVideoEntry(
            file: RemoteFile(name: "stale.mkv", path: "/folderD/stale.mkv", size: 500, isDirectory: false, modifiedDate: nil, type: .video),
            parentDirectory: "/folderD"
        )
        let switched = try ManualLibrarySyncService.syncMergedTVShow(
            connection: conn,
            service: service,
            showTitle: "Fresh Merged Show",
            orderedVideos: [vStale],
            hasCachedShowMetadata: false,
            in: context
        )
        let switchedItem = switched.affectedItems.first!
        XCTAssertNil(switchedItem.overview)
        XCTAssertNil(switchedItem.year)
        XCTAssertNil(switchedItem.tmdbID)
        XCTAssertNil(switchedItem.posterURL)
        XCTAssertEqual(switched.thumbnailItemIDs.count, 1)

        // Second sync drops v1, keeps v2, adds v3 (and changes order)
        let diff = ManualLibrarySyncService.diffSummary(
            connectionId: conn.id,
            showTitle: "my merged show",
            orderedVideos: [v3, v2],
            in: context
        )
        XCTAssertEqual(diff.addedCount, 1)
        XCTAssertEqual(diff.removedCount, 1)

        let second = try ManualLibrarySyncService.syncMergedTVShow(
            connection: conn,
            service: service,
            showTitle: "My Merged Show",
            orderedVideos: [v3, v2],
            hasCachedShowMetadata: true,
            in: context
        )
        XCTAssertEqual(second.insertedCount, 1)
        XCTAssertEqual(second.updatedCount, 1)
        XCTAssertEqual(second.removedCount, 1)
        XCTAssertTrue(second.metadataGroups.isEmpty)

        let all = try context.fetch(FetchDescriptor<MediaItem>())
            .filter { $0.seriesId == ManualTVShowKey.make(showTitle: "My Merged Show") }
            .sorted(by: ScannedShowGrouping.episodeSortPredicate)
        XCTAssertEqual(all.map(\.originalFileName), ["Third.mkv", "Second.mkv"])
        XCTAssertEqual(all.map(\.episodeNumber), [1, 2])
        XCTAssertEqual(all.map(\.seasonNumber), [1, 1])
        XCTAssertEqual(all.first?.seriesPosterURL, remoteShowPoster)
    }

    func testSyncAsMoviesRecognizesStrictTVFoldersAndRestAsMovies() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let conn = SavedConnection(name: "Drive", type: .webdav, host: "example.com")
        context.insert(conn)

        let entries = [
            ManualSyncVideoEntry(
                file: RemoteFile(name: "02.mp4", path: "/MyShow (2021)/Season 01/02.mp4", size: 100, isDirectory: false, modifiedDate: nil, type: .video),
                parentDirectory: "/MyShow (2021)/Season 01"
            ),
            ManualSyncVideoEntry(
                file: RemoteFile(name: "01.mkv", path: "/MyShow (2021)/Season 01/01.mkv", size: 100, isDirectory: false, modifiedDate: nil, type: .video),
                parentDirectory: "/MyShow (2021)/Season 01"
            ),
            ManualSyncVideoEntry(
                file: RemoteFile(name: "s2ep1.mkv", path: "/MyShow (2021)/第二季/s2ep1.mkv", size: 100, isDirectory: false, modifiedDate: nil, type: .video),
                parentDirectory: "/MyShow (2021)/第二季"
            ),
            ManualSyncVideoEntry(
                file: RemoteFile(name: "Movie (2019).mkv", path: "/Movies/Movie (2019).mkv", size: 200, isDirectory: false, modifiedDate: nil, type: .video),
                parentDirectory: "/Movies"
            ),
        ]

        let result = try ManualLibrarySyncService.syncAsMovies(
            connection: conn,
            service: StubManualSyncFileService(),
            videos: entries,
            cachedRecordKeys: [],
            in: context
        )

        XCTAssertEqual(result.insertedCount, 4)
        let episodes = result.affectedItems
            .filter { $0.mediaType == .tvEpisode }
            .sorted(by: ScannedShowGrouping.episodeSortPredicate)
        XCTAssertEqual(episodes.count, 3)
        XCTAssertEqual(episodes.map(\.seasonNumber), [1, 1, 2])
        XCTAssertEqual(episodes.map(\.episodeNumber), [1, 2, 1])
        XCTAssertEqual(episodes.map(\.originalFileName), ["01.mkv", "02.mp4", "s2ep1.mkv"])
        XCTAssertTrue(episodes.allSatisfy { $0.showTitle == "MyShow" && $0.year == 2021 && $0.seriesId == nil })
        XCTAssertEqual(ScannedShowGrouping.summaries(from: result.affectedItems).count, 1)

        let movies = result.affectedItems.filter { $0.mediaType == .movie }
        XCTAssertEqual(movies.count, 1)
        XCTAssertEqual(movies.first?.title, "Movie")
        XCTAssertEqual(movies.first?.year, 2019)
        XCTAssertEqual(result.metadataGroups.count, 2)
    }

    func testManualMergeDoesNotDeleteSameNameStrictTVShowAndDowngradeClearsMetadata() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let conn = SavedConnection(name: "Drive", type: .webdav, host: "example.com")
        context.insert(conn)

        let existingEp1 = MediaItem(
            title: LocalizedFormat.episodeLabel(1),
            fileURL: URL(string: "vanmo://playback/webdav/SameName/Season%2001/01.mkv")!,
            mediaType: .tvEpisode,
            fileSize: 100
        )
        existingEp1.sourceConnectionId = conn.id
        existingEp1.serverId = "/SameName/Season 01/01.mkv"
        existingEp1.originalFileName = "01.mkv"
        existingEp1.showTitle = "SameName"
        existingEp1.seriesId = nil
        existingEp1.seasonNumber = 1
        existingEp1.episodeNumber = 1
        existingEp1.overview = "Old TV overview"
        existingEp1.tmdbID = 555
        existingEp1.posterURL = URL(string: "https://assets.fanart.tv/old-tv.jpg")!
        context.insert(existingEp1)

        let existingEp2 = MediaItem(
            title: LocalizedFormat.episodeLabel(2),
            fileURL: URL(string: "vanmo://playback/webdav/SameName/Season%2001/02.mkv")!,
            mediaType: .tvEpisode,
            fileSize: 100
        )
        existingEp2.sourceConnectionId = conn.id
        existingEp2.serverId = "/SameName/Season 01/02.mkv"
        existingEp2.originalFileName = "02.mkv"
        existingEp2.showTitle = "SameName"
        existingEp2.seriesId = nil
        existingEp2.seasonNumber = 1
        existingEp2.episodeNumber = 2
        context.insert(existingEp2)
        try context.save()

        let merged = try ManualLibrarySyncService.syncMergedTVShow(
            connection: conn,
            service: StubManualSyncFileService(),
            showTitle: "SameName",
            orderedVideos: [
                ManualSyncVideoEntry(
                    file: RemoteFile(name: "clip.mp4", path: "/Other/clip.mp4", size: 50, isDirectory: false, modifiedDate: nil, type: .video),
                    parentDirectory: "/Other"
                )
            ],
            hasCachedShowMetadata: false,
            in: context
        )
        XCTAssertEqual(merged.removedCount, 0)

        let incremental = try ManualLibrarySyncService.syncAsMovies(
            connection: conn,
            service: StubManualSyncFileService(),
            videos: [
                ManualSyncVideoEntry(
                    file: RemoteFile(name: "03.mkv", path: "/SameName/Season 01/03.mkv", size: 120, isDirectory: false, modifiedDate: nil, type: .video),
                    parentDirectory: "/SameName/Season 01"
                )
            ],
            cachedRecordKeys: [],
            in: context
        )
        XCTAssertEqual(incremental.affectedItems.first?.episodeNumber, 3)

        let downgrade = try ManualLibrarySyncService.syncAsMovies(
            connection: conn,
            service: StubManualSyncFileService(),
            videos: [
                ManualSyncVideoEntry(
                    file: RemoteFile(name: "01.mkv", path: "/SameName/Season 01/01.mkv", size: 100, isDirectory: false, modifiedDate: nil, type: .video),
                    parentDirectory: "/Movies"
                )
            ],
            cachedRecordKeys: [],
            in: context
        )
        let downgraded = downgrade.affectedItems.first!
        XCTAssertEqual(downgraded.mediaType, .movie)
        XCTAssertNil(downgraded.overview)
        XCTAssertNil(downgraded.tmdbID)
        XCTAssertNil(downgraded.posterURL)
        XCTAssertEqual(downgrade.metadataGroups.count, 1)
    }

    func testExpandSelectionsRecursesAndDeduplicatesInOrder() async throws {
        let f1 = RemoteFile(name: "A.mkv", path: "/root/sub/A.mkv", size: 1, isDirectory: false, modifiedDate: nil, type: .video)
        let f2 = RemoteFile(name: "B.mkv", path: "/root/sub/B.mkv", size: 2, isDirectory: false, modifiedDate: nil, type: .video)
        let dir = RemoteFile(name: "sub", path: "/root/sub", size: 0, isDirectory: true, modifiedDate: nil, type: .directory)
        let service = StubManualSyncFileService(directories: ["/root/sub": [f2, f1]])

        let expanded = try await ManualLibrarySyncService.expandSelections(
            [
                ManualSyncSelectionItem(file: f2, parentDirectory: "/root/sub"),
                ManualSyncSelectionItem(file: dir, parentDirectory: "/root")
            ],
            service: service
        )
        XCTAssertEqual(expanded.map(\.displayName), ["B.mkv", "A.mkv"])
    }
}
