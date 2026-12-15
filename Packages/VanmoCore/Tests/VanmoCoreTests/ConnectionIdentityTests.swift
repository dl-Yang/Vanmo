import SwiftData
import XCTest
@testable import VanmoCore

@MainActor
final class ConnectionIdentityTests: XCTestCase {
    func testHostNormalizationIgnoresSchemePathAndTrailingDot() {
        let https = ConnectionIdentity.make(
            type: .emby,
            host: "https://Emby.Example.com./library",
            port: 8096,
            username: "Ada"
        )
        let bare = ConnectionIdentity.make(
            type: .emby,
            host: "emby.example.com",
            port: 8096,
            username: "ada"
        )
        XCTAssertEqual(https, bare)
    }

    func testEmptyAndNilUsernameShareIdentity() {
        let empty = ConnectionIdentity.make(type: .smb, host: "nas.local", port: 445, username: "  ")
        let missing = ConnectionIdentity.make(type: .smb, host: "nas.local", port: 445, username: nil)
        XCTAssertEqual(empty, missing)
    }

    func testZeroPortMatchesTypeDefault() {
        let implicit = ConnectionIdentity.make(type: .smb, host: "nas.local", port: 0, username: nil)
        let explicit = ConnectionIdentity.make(type: .smb, host: "nas.local", port: 445, username: nil)
        XCTAssertEqual(implicit, explicit)
    }

    func testSMBGuestSharesIdentityWithEmptyUsername() {
        let guest = ConnectionIdentity.make(type: .smb, host: "nas.local", port: 445, username: "Guest")
        let missing = ConnectionIdentity.make(type: .smb, host: "nas.local", port: 445, username: nil)
        XCTAssertEqual(guest, missing)
    }

    func testDifferentUsernameIsDifferentIdentity() {
        let ada = ConnectionIdentity.make(type: .emby, host: "emby.local", port: 8096, username: "ada")
        let bob = ConnectionIdentity.make(type: .emby, host: "emby.local", port: 8096, username: "bob")
        XCTAssertNotEqual(ada, bob)
    }

    func testOAuthAndLocalFolderAreNotDeduplicated() {
        XCTAssertNil(ConnectionIdentity.make(type: .googleDrive, host: "oauth", port: 443, username: "user"))
        XCTAssertNil(ConnectionIdentity.make(type: .localFolder, host: "", port: 0, username: nil))
    }

    func testOAuthAccountKeyIgnoresPlaceholderHost() {
        let phone = ConnectionIdentity.make(
            type: .googleDrive,
            host: "oauth",
            port: 443,
            username: nil,
            accountKey: " permission-1 "
        )
        let mac = ConnectionIdentity.make(
            type: .googleDrive,
            host: "accounts.google.com",
            port: 0,
            username: "ada",
            accountKey: "permission-1"
        )
        XCTAssertEqual(phone, mac)
    }

    func testDistinctOAuthAccountKeysStaySeparate() {
        let first = ConnectionIdentity.make(
            type: .oneDrive,
            host: "oauth",
            port: 443,
            username: nil,
            accountKey: "drive-a"
        )
        let second = ConnectionIdentity.make(
            type: .oneDrive,
            host: "oauth",
            port: 443,
            username: nil,
            accountKey: "drive-b"
        )
        XCTAssertNotEqual(first, second)
    }

    func testPasswordIdentityIgnoresAccountKey() {
        let plain = ConnectionIdentity.make(type: .smb, host: "nas.local", port: 445, username: "ada")
        let keyed = ConnectionIdentity.make(
            type: .smb,
            host: "nas.local",
            port: 445,
            username: "ada",
            accountKey: "not-used"
        )
        XCTAssertEqual(plain, keyed)
    }

    func testPlexAccountKeyIgnoresEndpoint() {
        let lan = ConnectionIdentity.make(
            type: .plex,
            host: "http://192.168.1.20:32400",
            port: 32400,
            username: "Alice",
            accountKey: ConnectionIdentity.plexAccountKey(
                serverClientIdentifier: "server-1",
                accountName: "Alice"
            )
        )
        let relay = ConnectionIdentity.make(
            type: .plex,
            host: "https://relay.example:443",
            port: 443,
            username: "alice",
            accountKey: ConnectionIdentity.plexAccountKey(
                serverClientIdentifier: "server-1",
                accountName: " alice "
            )
        )
        XCTAssertEqual(lan, relay)
        XCTAssertNil(ConnectionIdentity.plexAccountKey(serverClientIdentifier: "server-1", accountName: " "))
        XCTAssertNil(ConnectionIdentity.plexAccountKey(serverClientIdentifier: " ", accountName: "alice"))
    }

    func testPlexWithoutAccountKeyKeepsHostIdentity() {
        let lan = ConnectionIdentity.make(
            type: .plex,
            host: "http://192.168.1.20:32400",
            port: 32400,
            username: "alice"
        )
        let sameHost = ConnectionIdentity.make(
            type: .plex,
            host: "192.168.1.20",
            port: 0,
            username: "Alice"
        )
        let relay = ConnectionIdentity.make(
            type: .plex,
            host: "relay.example",
            port: 443,
            username: "alice"
        )
        XCTAssertEqual(lan, sameHost)
        XCTAssertNotEqual(lan, relay)
    }

    func testResolveForSaveReusesLiveRowAndLiftsTombstone() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let existing = SavedConnection(
            name: "Old",
            type: .emby,
            host: "emby.local",
            port: 8096,
            username: "ada"
        )
        context.insert(existing)
        ConnectionVisibility.upsertTombstone(for: existing.id, in: context)
        try context.save()

        let resolved = ConnectionIdentity.resolveForSave(
            name: "Public Emby",
            type: .emby,
            host: "https://emby.local",
            port: 8096,
            username: "Ada",
            path: nil,
            bookmarkData: nil,
            in: context
        )

        XCTAssertTrue(resolved.reused)
        XCTAssertEqual(resolved.connection.id, existing.id)
        XCTAssertEqual(resolved.connection.name, "Public Emby")
        XCTAssertTrue(ConnectionVisibility.hiddenConnectionIDs(in: context).isEmpty)
        XCTAssertEqual(try context.fetch(FetchDescriptor<SavedConnection>()).count, 1)
    }

    func testHideDuplicatesKeepsEarlierAddedAtAndDeletesTheRest() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let earlier = SavedConnection(name: "First", type: .emby, host: "emby.local", port: 8096, username: "ada")
        earlier.addedAt = Date(timeIntervalSince1970: 1)
        let later = SavedConnection(name: "Second", type: .emby, host: "https://emby.local", port: 8096, username: "Ada")
        later.addedAt = Date(timeIntervalSince1970: 2)
        context.insert(earlier)
        context.insert(later)
        try context.save()

        let suiteName = "ConnectionIdentityTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let visible = ConnectionIdentity.hideDuplicates([later, earlier], in: context, defaults: defaults)

        XCTAssertEqual(visible.map(\.id), [earlier.id])
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<SavedConnection>()).map(\.id)), Set([earlier.id]))
        XCTAssertTrue(ConnectionVisibility.hiddenConnectionIDs(in: context).isEmpty)
        XCTAssertTrue(CloudSyncedConnectionActivation.processedIDs(defaults: defaults).contains(later.id))
        XCTAssertTrue(ConnectionIdentity.isDuplicate(later, of: [earlier, later]))
        XCTAssertFalse(ConnectionIdentity.isDuplicate(earlier, of: [earlier]))
    }

    func testCollapseRemapsLocalMediaAndDeletesLoserCloudRow() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let earlier = SavedConnection(name: "Mac", type: .smb, host: "nas.local", port: 445, username: nil)
        earlier.addedAt = Date(timeIntervalSince1970: 1)
        let later = SavedConnection(name: "iOS", type: .smb, host: "nas.local", port: 0, username: "guest")
        later.addedAt = Date(timeIntervalSince1970: 2)
        context.insert(earlier)
        context.insert(later)

        let item = MediaItem(title: "Movie", fileURL: URL(fileURLWithPath: "/tmp/movie.mkv"))
        item.serverId = "/MacShare/movie.mkv"
        item.sourceConnectionId = later.id
        context.insert(item)

        let laterKey = "conn:\(later.id.uuidString.lowercased())|/macshare/movie.mkv"
        let state = CloudMediaState(
            mediaKey: laterKey,
            mediaItemID: item.id,
            sourceConnectionId: later.id
        )
        state.lastPlaybackPosition = 40
        context.insert(state)

        let bookmark = FolderBookmark(
            title: "Share",
            connectionId: later.id,
            connectionName: "iOS",
            path: "/MacShare"
        )
        context.insert(bookmark)
        try context.save()

        let removed = ConnectionIdentity.collapseDuplicates(in: context)
        try context.save()

        XCTAssertEqual(removed, [later.id])
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<SavedConnection>()).map(\.id)), Set([earlier.id]))
        XCTAssertEqual(item.sourceConnectionId, earlier.id)
        XCTAssertEqual(state.sourceConnectionId, earlier.id)
        XCTAssertEqual(state.mediaKey, "conn:\(earlier.id.uuidString.lowercased())|/macshare/movie.mkv")
        XCTAssertEqual(bookmark.connectionId, earlier.id)
        XCTAssertTrue(ConnectionVisibility.hiddenConnectionIDs(in: context).isEmpty)
    }

    func testCollapseKeepsWinnerUserDeleteTombstone() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let earlier = SavedConnection(name: "First", type: .smb, host: "nas.local", port: 445, username: nil)
        earlier.addedAt = Date(timeIntervalSince1970: 1)
        let later = SavedConnection(name: "Second", type: .smb, host: "nas.local", port: 445, username: nil)
        later.addedAt = Date(timeIntervalSince1970: 2)
        context.insert(earlier)
        context.insert(later)
        ConnectionVisibility.upsertTombstone(for: earlier.id, in: context)
        try context.save()

        let visible = ConnectionIdentity.hideDuplicates([later], in: context)

        XCTAssertTrue(visible.isEmpty)
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<SavedConnection>()).map(\.id)), Set([earlier.id]))
        XCTAssertEqual(ConnectionVisibility.hiddenConnectionIDs(in: context), Set([earlier.id]))
    }

    func testCollapseDoesNotLiftWhenBothAreTombstoned() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let earlier = SavedConnection(name: "First", type: .smb, host: "nas.local", port: 445, username: nil)
        earlier.addedAt = Date(timeIntervalSince1970: 1)
        let later = SavedConnection(name: "Second", type: .smb, host: "nas.local", port: 445, username: nil)
        later.addedAt = Date(timeIntervalSince1970: 2)
        context.insert(earlier)
        context.insert(later)
        ConnectionVisibility.upsertTombstone(for: earlier.id, in: context)
        ConnectionVisibility.upsertTombstone(for: later.id, in: context)
        try context.save()

        let visible = ConnectionIdentity.hideDuplicates([earlier, later], in: context)

        XCTAssertTrue(visible.isEmpty)
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<SavedConnection>()).map(\.id)), Set([earlier.id]))
        XCTAssertEqual(ConnectionVisibility.hiddenConnectionIDs(in: context), Set([earlier.id]))
    }

    func testExistingMatchPrefersVisibleOverTombstoned() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let hidden = SavedConnection(name: "Hidden", type: .webdav, host: "dav.local", port: 443, username: "ada")
        hidden.addedAt = Date(timeIntervalSince1970: 1)
        let visible = SavedConnection(name: "Visible", type: .webdav, host: "dav.local", port: 443, username: "ada")
        visible.addedAt = Date(timeIntervalSince1970: 2)
        context.insert(hidden)
        context.insert(visible)
        ConnectionVisibility.upsertTombstone(for: hidden.id, in: context)
        try context.save()

        let match = ConnectionIdentity.existingMatch(
            type: .webdav,
            host: "dav.local",
            port: 443,
            username: "ada",
            in: context
        )
        XCTAssertEqual(match?.id, visible.id)
    }

    func testResolveForSaveReusesOAuthRowWithSameAccountKey() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let existing = SavedConnection(name: "Phone Drive", type: .googleDrive, host: "oauth", port: 443, username: nil)
        existing.accountKey = "permission-1"
        existing.addedAt = Date(timeIntervalSince1970: 1)
        context.insert(existing)
        try context.save()

        let resolved = ConnectionIdentity.resolveForSave(
            name: "Mac Drive",
            type: .googleDrive,
            host: "oauth",
            port: 443,
            username: nil,
            path: nil,
            bookmarkData: nil,
            accountKey: "permission-1",
            in: context
        )

        XCTAssertTrue(resolved.reused)
        XCTAssertEqual(resolved.connection.id, existing.id)
        XCTAssertEqual(resolved.connection.accountKey, "permission-1")
        XCTAssertEqual(try context.fetch(FetchDescriptor<SavedConnection>()).count, 1)
    }

    func testCollapseMergesOAuthRowsThatShareAnAccountKey() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let earlier = SavedConnection(name: "Phone", type: .baiduNetdisk, host: "oauth", port: 443, username: nil)
        earlier.accountKey = "uk-9"
        earlier.addedAt = Date(timeIntervalSince1970: 1)
        let later = SavedConnection(name: "Mac", type: .baiduNetdisk, host: "oauth", port: 443, username: "someone")
        later.accountKey = "uk-9"
        later.addedAt = Date(timeIntervalSince1970: 2)
        context.insert(earlier)
        context.insert(later)
        try context.save()

        let removed = ConnectionIdentity.collapseDuplicates(in: context)

        XCTAssertEqual(removed, [later.id])
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<SavedConnection>()).map(\.id)), [earlier.id])
    }

    func testAdoptLegacyPlexRowMatchesAnyListedEndpoint() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let existing = SavedConnection(
            name: "Old",
            type: .plex,
            host: "http://192.168.1.20:32400",
            port: 32400,
            username: "alice"
        )
        context.insert(existing)
        try context.save()

        ConnectionIdentity.adoptLegacyPlexRows(
            accountKey: "server-1|alice",
            username: "Alice",
            endpoints: [
                (host: "https://relay.example:443", port: 443),
                (host: "http://192.168.1.20:32400", port: 32400),
            ],
            in: context
        )

        XCTAssertEqual(existing.accountKey, "server-1|alice")
        let resolved = ConnectionIdentity.resolveForSave(
            name: "New",
            type: .plex,
            host: "https://relay.example:443",
            port: 443,
            username: "alice",
            path: nil,
            bookmarkData: nil,
            accountKey: "server-1|alice",
            in: context
        )
        XCTAssertTrue(resolved.reused)
        XCTAssertEqual(resolved.connection.id, existing.id)
        XCTAssertEqual(try context.fetch(FetchDescriptor<SavedConnection>()).count, 1)
    }

    func testAdoptLegacyPlexRowDoesNotReplaceADifferentAccountKey() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let existing = SavedConnection(
            name: "Other",
            type: .plex,
            host: "http://192.168.1.20:32400",
            port: 32400,
            username: "alice"
        )
        existing.accountKey = "other-server|alice"
        context.insert(existing)
        try context.save()

        ConnectionIdentity.adoptLegacyPlexRows(
            accountKey: "server-1|alice",
            username: "alice",
            endpoints: [(host: "http://192.168.1.20:32400", port: 32400)],
            in: context
        )

        XCTAssertEqual(existing.accountKey, "other-server|alice")
    }

    func testCollapseKeepsDistinctOAuthAccounts() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let first = SavedConnection(name: "A", type: .box, host: "oauth", port: 443, username: nil)
        first.accountKey = "box-user-1"
        let second = SavedConnection(name: "B", type: .box, host: "oauth", port: 443, username: nil)
        second.accountKey = "box-user-2"
        context.insert(first)
        context.insert(second)
        try context.save()

        let removed = ConnectionIdentity.collapseDuplicates(in: context)

        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(try context.fetch(FetchDescriptor<SavedConnection>()).count, 2)
    }

    private func makeContainer() throws -> ModelContainer {
        try ModelContainerFactory.makeContainerThrowing(
            cloudKitDatabase: .none,
            isStoredInMemoryOnly: true
        )
    }
}
