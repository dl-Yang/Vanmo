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
