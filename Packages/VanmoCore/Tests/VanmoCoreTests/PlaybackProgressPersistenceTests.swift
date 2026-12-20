import SwiftData
import XCTest
@testable import VanmoCore

final class PlaybackProgressPersistenceTests: XCTestCase {
    @MainActor
    func testPersistProgressOnDetachedItemUpdatesExistingStoredRecordByServerId() throws {
        let context = try makeContext()
        let connectionId = UUID()

        let stored = MediaItem(
            title: "Dune",
            fileURL: URL(string: "https://emby.example/emby/Videos/101/stream?static=true")!,
            mediaType: .movie,
            duration: 3600
        )
        stored.sourceConnectionId = connectionId
        stored.serverId = "101"
        stored.lastPlaybackPosition = 120
        context.insert(stored)
        try context.save()

        let detached = MediaItem(
            title: "Dune",
            fileURL: URL(string: "https://emby.example/emby/Videos/101/stream?static=true")!,
            mediaType: .movie,
            duration: 3600
        )
        detached.sourceConnectionId = connectionId
        detached.serverId = "101"

        let saved = PlaybackProgressPersistence.persistProgress(
            for: detached,
            position: 1450,
            duration: 3600,
            hasPreparedPlayback: true,
            in: context
        )

        XCTAssertNotNil(saved)
        XCTAssertEqual(stored.lastPlaybackPosition, 1450)
        XCTAssertEqual(detached.lastPlaybackPosition, 1450)
        XCTAssertNotNil(stored.lastPlayedAt)
    }

    @MainActor
    func testPersistProgressSkipsWhenPlaybackNotPreparedAndDoesNotZeroOutExistingPosition() throws {
        let context = try makeContext()
        let stored = MediaItem(
            title: "Blade Runner",
            fileURL: URL(fileURLWithPath: "/tmp/br.mkv"),
            mediaType: .movie,
            duration: 7200
        )
        stored.lastPlaybackPosition = 2200
        context.insert(stored)
        try context.save()

        let saved = PlaybackProgressPersistence.persistProgress(
            for: stored,
            position: 0,
            duration: 0,
            hasPreparedPlayback: false,
            in: context
        )

        XCTAssertNil(saved)
        XCTAssertEqual(stored.lastPlaybackPosition, 2200)
    }

    @MainActor
    func testResolveStartPositionReadsStoredProgressForDetachedItemAndRespectsToggle() throws {
        let context = try makeContext()
        let connectionId = UUID()

        let stored = MediaItem(
            title: "Arrival",
            fileURL: URL(string: "https://emby.example/emby/Videos/202/stream?static=true")!,
            mediaType: .movie,
            duration: 5000
        )
        stored.sourceConnectionId = connectionId
        stored.serverId = "202"
        stored.lastPlaybackPosition = 980
        stored.lastPlayedAt = Date()
        stored.subtitlePreference = "embedded:2"
        context.insert(stored)
        try context.save()

        let detached = MediaItem(
            title: "Arrival",
            fileURL: URL(string: "https://emby.example/emby/Videos/202/stream?static=true")!,
            mediaType: .movie,
            duration: 5000
        )
        detached.sourceConnectionId = connectionId
        detached.serverId = "202"

        let resolved = PlaybackProgressPersistence.resolveStartPosition(
            for: detached,
            in: context,
            resumeEnabled: true
        )
        XCTAssertEqual(resolved, 980, accuracy: 0.01)
        XCTAssertEqual(detached.subtitlePreference, "embedded:2")

        let disabled = PlaybackProgressPersistence.resolveStartPosition(
            for: detached,
            in: context,
            resumeEnabled: false
        )
        XCTAssertEqual(disabled, 0)
    }

    @MainActor
    func testResolveStartPositionRestartsFromZeroWhenWatchedNearEnd() {
        let item = MediaItem(
            title: "Finished Movie",
            fileURL: URL(fileURLWithPath: "/tmp/finished.mkv"),
            mediaType: .movie,
            duration: 1800
        )
        item.isWatched = true
        item.lastPlaybackPosition = 1796

        let resolved = PlaybackProgressPersistence.resolveStartPosition(
            for: item,
            in: nil,
            resumeEnabled: true
        )
        XCTAssertEqual(resolved, 0)
    }

    @MainActor
    func testPersistSubtitlePreferenceUpdatesStoredItemForDetachedMedia() throws {
        let context = try makeContext()
        let fileURL = URL(fileURLWithPath: "/tmp/subtest.mkv")
        let stored = MediaItem(title: "SubTest", fileURL: fileURL, mediaType: .movie)
        context.insert(stored)
        try context.save()

        let detached = MediaItem(title: "SubTest", fileURL: fileURL, mediaType: .movie)
        PlaybackProgressPersistence.persistSubtitlePreference("embedded:3", for: detached, in: context)

        XCTAssertEqual(stored.subtitlePreference, "embedded:3")
        XCTAssertEqual(detached.subtitlePreference, "embedded:3")
    }

    @MainActor
    func testPersistProgressInsertsDetachedMediaServerItemWithoutCloudSync() throws {
        let context = try makeContext()
        let connection = SavedConnection(
            name: "Emby",
            type: .emby,
            host: "emby.example.com",
            port: 443
        )
        context.insert(connection)
        try context.save()

        let detached = MediaItem(
            title: "Cache Movie",
            fileURL: URL(string: "https://emby.example.com/emby/Videos/999/stream?static=true")!,
            mediaType: .movie,
            duration: 3000
        )
        detached.sourceConnectionId = connection.id
        detached.serverId = "999"

        let saved = PlaybackProgressPersistence.persistProgress(
            for: detached,
            position: 400,
            duration: 3000,
            hasPreparedPlayback: true,
            in: context
        )

        XCTAssertNotNil(saved)
        XCTAssertFalse(detached.isProgressCloudSynced)
        XCTAssertFalse(detached.isFavoriteCloudSynced)
        XCTAssertNotNil(detached.modelContext)
    }

    @MainActor
    func testSyncStatesUpdatesDetachedItemsByServerIdAndURL() throws {
        let context = try makeContext()
        let connectionId = UUID()

        let older = MediaItem(
            title: "Server Movie",
            fileURL: URL(string: "https://emby.example/emby/Videos/201/stream?static=true")!,
            mediaType: .movie,
            duration: 3600
        )
        older.sourceConnectionId = connectionId
        older.serverId = "201"
        older.lastPlaybackPosition = 100
        older.lastPlayedAt = Date(timeIntervalSince1970: 1000)

        let newer = MediaItem(
            title: "Server Movie",
            fileURL: URL(string: "https://emby.example/emby/Videos/201/stream?static=true")!,
            mediaType: .movie,
            duration: 3600
        )
        newer.sourceConnectionId = connectionId
        newer.serverId = "201"
        newer.lastPlaybackPosition = 900
        newer.lastPlayedAt = Date(timeIntervalSince1970: 2000)
        newer.isFavorite = true
        newer.isWatched = true

        let byURLStored = MediaItem(
            title: "URL Movie",
            fileURL: URL(fileURLWithPath: "/tmp/url-movie.mkv"),
            mediaType: .movie,
            duration: 1800
        )
        byURLStored.sourceConnectionId = connectionId
        byURLStored.lastPlaybackPosition = 420
        byURLStored.lastPlayedAt = Date(timeIntervalSince1970: 1500)

        context.insert(older)
        context.insert(newer)
        context.insert(byURLStored)
        try context.save()

        let detachedServer = MediaItem(
            title: "Server Movie",
            fileURL: URL(string: "https://emby.example/emby/Videos/201/stream?static=true")!,
            mediaType: .movie,
            duration: 0
        )
        detachedServer.sourceConnectionId = connectionId
        detachedServer.serverId = "201"

        let detachedURL = MediaItem(
            title: "URL Movie",
            fileURL: URL(fileURLWithPath: "/tmp/url-movie.mkv"),
            mediaType: .movie,
            duration: 1800
        )
        detachedURL.sourceConnectionId = connectionId

        PlaybackProgressPersistence.syncStates(for: [detachedServer, detachedURL, newer], in: context)

        XCTAssertEqual(detachedServer.lastPlaybackPosition, 900)
        XCTAssertEqual(detachedServer.duration, 3600)
        XCTAssertTrue(detachedServer.isFavorite)
        XCTAssertTrue(detachedServer.isWatched)
        XCTAssertEqual(detachedURL.lastPlaybackPosition, 420)
    }

    @MainActor
    func testSyncStatesHandlesNilConnectionFallbackURLAndIsolation() throws {
        let context = try makeContext()
        let connA = UUID()
        let connB = UUID()

        let storedNilConn = MediaItem(
            title: "Local",
            fileURL: URL(fileURLWithPath: "/tmp/shared.mkv"),
            mediaType: .movie,
            duration: 1200
        )
        storedNilConn.sourceConnectionId = nil
        storedNilConn.lastPlaybackPosition = 300

        let storedConnB = MediaItem(
            title: "Remote B",
            fileURL: URL(fileURLWithPath: "/tmp/shared.mkv"),
            mediaType: .movie,
            duration: 1200
        )
        storedConnB.sourceConnectionId = connB
        storedConnB.lastPlaybackPosition = 888

        let deletedStored = MediaItem(
            title: "Deleted",
            fileURL: URL(fileURLWithPath: "/tmp/deleted.mkv"),
            mediaType: .movie,
            duration: 1200
        )
        deletedStored.sourceConnectionId = connA
        deletedStored.lastPlaybackPosition = 500
        context.insert(storedNilConn)
        context.insert(storedConnB)
        context.insert(deletedStored)
        try context.save()
        context.delete(deletedStored)

        let detachedNil = MediaItem(
            title: "Local",
            fileURL: URL(fileURLWithPath: "/tmp/shared.mkv"),
            mediaType: .movie,
            duration: 1200
        )
        detachedNil.sourceConnectionId = nil

        let detachedServerFallbackURL = MediaItem(
            title: "Remote B",
            fileURL: URL(fileURLWithPath: "/tmp/shared.mkv"),
            mediaType: .movie,
            duration: 1200
        )
        detachedServerFallbackURL.sourceConnectionId = connB
        detachedServerFallbackURL.serverId = "non-matching-id"

        let detachedConnA = MediaItem(
            title: "Deleted",
            fileURL: URL(fileURLWithPath: "/tmp/deleted.mkv"),
            mediaType: .movie,
            duration: 1200
        )
        detachedConnA.sourceConnectionId = connA

        PlaybackProgressPersistence.syncStates(
            for: [detachedNil, detachedServerFallbackURL, detachedConnA],
            in: context
        )

        XCTAssertEqual(detachedNil.lastPlaybackPosition, 300)
        XCTAssertEqual(detachedServerFallbackURL.lastPlaybackPosition, 888)
        XCTAssertEqual(detachedConnA.lastPlaybackPosition, 0)
    }

    private var container: ModelContainer?

    @MainActor
    private func makeContext() throws -> ModelContext {
        let container = try ModelContainerFactory.makeContainerThrowing(
            cloudKitDatabase: .none,
            isStoredInMemoryOnly: true
        )
        self.container = container
        return ModelContext(container)
    }
}
