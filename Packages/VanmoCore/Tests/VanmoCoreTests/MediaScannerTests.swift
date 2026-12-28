import XCTest
import SwiftData
@testable import VanmoCore

final class FileNameParserTests: XCTestCase {
    func testParsesMovieWithYear() {
        let parsed = FileNameParser.parse("Inception.2010.1080p.BluRay.x264.mkv")
        XCTAssertEqual(parsed.title, "Inception")
        XCTAssertEqual(parsed.year, 2010)
        XCTAssertFalse(parsed.isTV)

        let paren = FileNameParser.parse("Movie (2019).mkv")
        XCTAssertEqual(paren.title, "Movie")
        XCTAssertEqual(paren.year, 2019)
        XCTAssertFalse(paren.isTV)

        let fullWidth = FileNameParser.parse("盗梦空间（2010）.mp4")
        XCTAssertEqual(fullWidth.title, "盗梦空间")
        XCTAssertEqual(fullWidth.year, 2010)
        XCTAssertFalse(fullWidth.isTV)
    }

    func testParsesStandardEpisode() {
        let parsed = FileNameParser.parse("Breaking.Bad.S01E02.720p.mkv")
        XCTAssertTrue(parsed.isTV)
        XCTAssertEqual(parsed.season, 1)
        XCTAssertEqual(parsed.episode, 2)
        XCTAssertEqual(parsed.title, "Breaking Bad")
    }

    func testParsesChineseEpisode() {
        let parsed = FileNameParser.parse("庆余年.第01集.1080p.mp4")
        XCTAssertTrue(parsed.isTV)
        XCTAssertEqual(parsed.episode, 1)
        XCTAssertEqual(parsed.title, "庆余年")
        XCTAssertEqual(parsed.patternKind, .chineseEpisode)
    }

    func testParsesAdjacentChineseShowAndEpisode() {
        let parsed = FileNameParser.parse("咒术回战第01集.mp4")
        XCTAssertTrue(parsed.isTV)
        XCTAssertEqual(parsed.title, "咒术回战")
        XCTAssertEqual(parsed.episode, 1)
        XCTAssertEqual(parsed.patternKind, .chineseEpisode)
    }

    func testParsesChineseEpisodeHua() {
        let parsed = FileNameParser.parse("咒术回战第03话.mkv")
        XCTAssertTrue(parsed.isTV)
        XCTAssertEqual(parsed.title, "咒术回战")
        XCTAssertEqual(parsed.episode, 3)
        XCTAssertEqual(parsed.patternKind, .chineseEpisode)
    }

    func testParsesAnimeBracketEpisode() {
        let parsed = FileNameParser.parse("Demo.Anime.[12].mkv")
        XCTAssertTrue(parsed.isTV)
        XCTAssertEqual(parsed.episode, 12)
    }

    func testIgnoresSampleInPipeline() {
        let result = MediaIdentificationPipeline.identify(
            fileName: "Movie.2020.1080p.sample.mkv",
            directoryPath: "/Movies"
        )
        XCTAssertNil(result)
    }
}

final class DirectorySemanticsTests: XCTestCase {
    func testMovieFolderSemantics() {
        let semantics = DirectorySemanticsParser.parse(directoryPath: "/Media/Movies/Inception (2010)")
        XCTAssertEqual(semantics?.kind, .movieRoot)
        XCTAssertEqual(semantics?.title, "Inception")
        XCTAssertEqual(semantics?.year, 2010)
    }

    func testTVSeasonFolderSemantics() {
        let semantics = DirectorySemanticsParser.parse(directoryPath: "/TV/Breaking Bad (2008)/Season 01")
        XCTAssertEqual(semantics?.kind, .tvSeason)
        XCTAssertEqual(semantics?.showTitle, "Breaking Bad")
        XCTAssertEqual(semantics?.year, 2008)
        XCTAssertEqual(semantics?.season, 1)

        let rootShow = DirectorySemanticsParser.parse(directoryPath: "/TV/有钱男与贫穷女（2012）")
        XCTAssertEqual(rootShow?.kind, .tvShowRoot)
        XCTAssertEqual(rootShow?.showTitle, "有钱男与贫穷女")
        XCTAssertEqual(rootShow?.year, 2012)
    }

    func testSeasonFolderVariantsAndStrictTVShowParsing() {
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "Season 01"), 1)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "Season_2"), 2)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "S01"), 1)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "s1"), 1)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "Series 3"), 3)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "Season 00"), 0)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "Specials"), 0)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "SP"), 0)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "特别篇"), 0)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "番外篇"), 0)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "第一季"), 1)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "第十季"), 10)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "第十二季"), 12)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "第零季"), 0)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "第1季"), 1)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "01"), 1)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "1"), 1)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "00"), 0)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "第2期"), 2)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "1期"), 1)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "シーズン2"), 2)
        XCTAssertEqual(DirectorySemanticsParser.parseSeasonNumber(from: "시즌 1"), 1)
        XCTAssertNil(DirectorySemanticsParser.parseSeasonNumber(from: "2024"))
        XCTAssertNil(DirectorySemanticsParser.parseSeasonNumber(from: "100"))
        XCTAssertNil(DirectorySemanticsParser.parseSeasonNumber(from: "Movies"))

        let strict = DirectorySemanticsParser.parseStrictTVShowEpisode(directoryPath: "/有钱男与贫穷女（2012）/第一季")
        XCTAssertEqual(strict?.showTitle, "有钱男与贫穷女")
        XCTAssertEqual(strict?.year, 2012)
        XCTAssertEqual(strict?.season, 1)
        XCTAssertEqual(strict?.showDirectoryPath, "/有钱男与贫穷女（2012）")

        XCTAssertNil(DirectorySemanticsParser.parseStrictTVShowEpisode(directoryPath: "/Season 01"))
        XCTAssertNil(DirectorySemanticsParser.parseStrictTVShowEpisode(directoryPath: "/TV/Season 01"))
        XCTAssertNil(DirectorySemanticsParser.parseStrictTVShowEpisode(directoryPath: "/TV/Show/Season 01/01"))

        let mixedParens = DirectorySemanticsParser.parseTitleYear(from: "Foo (2019）")
        XCTAssertEqual(mixedParens.0, "Foo (2019）")
        XCTAssertNil(mixedParens.1)
    }
}

final class NFOMetadataParserTests: XCTestCase {
    func testParsesMovieNFOWithTMDBID() {
        let xml = """
        <movie>
            <title>Test Movie</title>
            <year>2020</year>
            <plot>Overview text</plot>
            <uniqueid type="tmdb" default="true">12345</uniqueid>
        </movie>
        """.data(using: .utf8)!

        let parsed = NFOMetadataParser.parse(data: xml, fileName: "movie.nfo")
        XCTAssertEqual(parsed?.title, "Test Movie")
        XCTAssertEqual(parsed?.year, 2020)
        XCTAssertEqual(parsed?.overview, "Overview text")
        XCTAssertEqual(parsed?.tmdbID, 12345)
        XCTAssertEqual(parsed?.kind, .movie)
    }

    func testSameNameMovieNFONotTreatedAsEpisode() {
        let xml = """
        <movie>
            <title>Inception</title>
            <year>2010</year>
        </movie>
        """.data(using: .utf8)!

        let parsed = NFOMetadataParser.parse(data: xml, fileName: "Inception.nfo")
        XCTAssertEqual(parsed?.kind, .movie)
        XCTAssertEqual(parsed?.title, "Inception")
    }

    func testParsesYearFromPremieredDate() {
        let xml = """
        <movie>
            <title>Demo</title>
            <premiered>2010-07-16</premiered>
        </movie>
        """.data(using: .utf8)!

        let parsed = NFOMetadataParser.parse(data: xml, fileName: "Demo.nfo")
        XCTAssertEqual(parsed?.year, 2010)
    }
}

final class MediaItemFactoryTests: XCTestCase {
    func testRemoteFileChangedDetectsModificationDate() {
        let item = MediaItem(title: "A", fileURL: URL(string: "file:///a.mkv")!, mediaType: .movie)
        item.originalFileName = "a.mkv"
        item.fileSize = 100
        item.remoteModifiedAt = Date(timeIntervalSince1970: 100)

        let unchanged = RemoteFile(
            name: "a.mkv",
            path: "/a.mkv",
            size: 100,
            isDirectory: false,
            modifiedDate: Date(timeIntervalSince1970: 100),
            type: .video
        )
        XCTAssertFalse(MediaItemFactory.remoteFileChanged(existing: item, file: unchanged, forceFullScan: false))

        let changed = RemoteFile(
            name: "a.mkv",
            path: "/a.mkv",
            size: 200,
            isDirectory: false,
            modifiedDate: Date(timeIntervalSince1970: 200),
            type: .video
        )
        XCTAssertTrue(MediaItemFactory.remoteFileChanged(existing: item, file: changed, forceFullScan: false))
    }

    func testApplyRemoteFileMetadataUpdatesURLAndSize() {
        let item = MediaItem(
            title: "Old",
            fileURL: URL(string: "https://example.com/old.mkv")!,
            mediaType: .movie,
            fileSize: 100
        )
        item.originalFileName = "Movie.2020.mkv"
        item.remoteModifiedAt = Date(timeIntervalSince1970: 100)

        let file = RemoteFile(
            name: "Movie.2020.mkv",
            path: "/Movies/Movie.2020.mkv",
            size: 500,
            isDirectory: false,
            modifiedDate: Date(timeIntervalSince1970: 200),
            type: .video
        )
        let newURL = URL(string: "https://example.com/new.mkv")!

        MediaItemFactory.applyRemoteFileMetadata(
            file,
            streamURL: newURL,
            connectionId: UUID(),
            directoryPath: "/Movies",
            nfoByFileName: [:],
            to: item
        )

        XCTAssertEqual(item.fileURL, newURL)
        XCTAssertEqual(item.fileSize, 500)
        XCTAssertEqual(item.remoteModifiedAt, file.modifiedDate)
        XCTAssertFalse(MediaItemFactory.remoteFileChanged(existing: item, file: file, forceFullScan: false))
    }

    func testIdentificationUsesDirectoryAndFilename() {
        let file = RemoteFile(
            name: "Breaking.Bad.S01E02.mkv",
            path: "/TV/Breaking Bad/Season 01/Breaking.Bad.S01E02.mkv",
            size: 1_000,
            isDirectory: false,
            modifiedDate: nil,
            type: .video
        )

        let item = MediaItemFactory.makeMediaItem(
            from: file,
            streamURL: URL(string: "file:///tv.mkv")!,
            connectionId: UUID(),
            directoryPath: "/TV/Breaking Bad/Season 01"
        )

        XCTAssertEqual(item?.mediaType, .tvEpisode)
        XCTAssertEqual(item?.showTitle, "Breaking Bad")
        XCTAssertEqual(item?.seasonNumber, 1)
        XCTAssertEqual(item?.episodeNumber, 2)
    }
}

@MainActor
final class MediaScannerTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        container = try ModelContainer(
            for: MediaItem.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = ModelContext(container)
    }

    func testIncrementalScanSkipsUnchangedItems() async throws {
        let connectionId = UUID()
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let service = MockRemoteFileService(filesByDirectory: [
            "/": [
                mockVideo(path: "/movie.mkv", name: "Movie.2020.mkv", size: 500, modified: modified)
            ]
        ])

        let scanner = MediaScanner(modelContainer: container)
        let first = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forConnectionRoot(forceFullScan: false)
        )
        XCTAssertEqual(first.insertedItems.count, 1)
        XCTAssertEqual(first.status, .completed)

        let second = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forConnectionRoot(forceFullScan: false)
        )
        XCTAssertEqual(second.insertedItems.count, 0)
        XCTAssertEqual(second.unchangedCount, 1)
    }

    func testIncrementalScanTreatsNormalizedPathsAsSameItem() async throws {
        let connectionId = UUID()
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let scanner = MediaScanner(modelContainer: container)
        let first = try await scanner.scanRemoteDirectory(
            service: MockRemoteFileService(filesByDirectory: [
                "/": [
                    mockVideo(path: "/movie.mkv", name: "Movie.2020.mkv", size: 500, modified: modified)
                ]
            ]),
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forConnectionRoot(forceFullScan: false)
        )
        XCTAssertEqual(first.insertedItems.count, 1)

        let second = try await scanner.scanRemoteDirectory(
            service: MockRemoteFileService(filesByDirectory: [
                "/": [
                    mockVideo(path: "movie.mkv", name: "Movie.2020.mkv", size: 500, modified: modified)
                ]
            ]),
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forConnectionRoot(forceFullScan: false)
        )
        XCTAssertEqual(second.insertedItems.count, 0)
        XCTAssertEqual(second.unchangedCount, 1)

        let items = try context.fetch(FetchDescriptor<MediaItem>())
            .filter { $0.sourceConnectionId == connectionId }
        XCTAssertEqual(items.count, 1)
    }

    func testFullScanPrunesMissingItems() async throws {
        let connectionId = UUID()
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        var files: [String: [RemoteFile]] = [
            "/": [
                mockVideo(path: "/a.mkv", name: "A.mkv", size: 100, modified: modified),
                mockVideo(path: "/b.mkv", name: "B.mkv", size: 100, modified: modified),
            ]
        ]
        let service = MockRemoteFileService(filesByDirectory: files)

        let scanner = MediaScanner(modelContainer: container)
        _ = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forConnectionRoot(forceFullScan: false)
        )

        files["/"] = [mockVideo(path: "/a.mkv", name: "A.mkv", size: 100, modified: modified)]
        service.filesByDirectory = files

        let result = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forConnectionRoot(forceFullScan: false)
        )

        XCTAssertEqual(result.prunedCount, 1)
        let remaining = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.serverId, "/a.mkv")
    }

    func testPartialScanDoesNotPrune() async throws {
        let connectionId = UUID()
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let service = MockRemoteFileService(filesByDirectory: [
            "/": [mockVideo(path: "/a.mkv", name: "A.mkv", size: 100, modified: modified)],
            "/sub": [mockVideo(path: "/sub/c.mkv", name: "C.mkv", size: 100, modified: modified)],
        ])

        let scanner = MediaScanner(modelContainer: container)
        _ = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forConnectionRoot(forceFullScan: false)
        )

        let partial = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/sub",
            connectionId: connectionId,
            in: context,
            options: .forPartialDirectory()
        )

        XCTAssertEqual(partial.prunedCount, 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).count, 2)
    }

    func testFailedDirectoryPreventsPrune() async throws {
        let connectionId = UUID()
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let service = MockRemoteFileService(
            filesByDirectory: [
                "/": [
                    mockVideo(path: "/a.mkv", name: "A.mkv", size: 100, modified: modified),
                    mockVideo(path: "/b.mkv", name: "B.mkv", size: 100, modified: modified),
                ]
            ]
        )

        let scanner = MediaScanner(modelContainer: container)
        _ = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forConnectionRoot(forceFullScan: false)
        )

        service.filesByDirectory["/"] = [
            mockVideo(path: "/a.mkv", name: "A.mkv", size: 100, modified: modified),
            RemoteFile(name: "bad", path: "/bad", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
        ]
        service.failingPaths = ["/bad"]

        let result = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forConnectionRoot(forceFullScan: false)
        )

        XCTAssertEqual(result.status, .partial)
        XCTAssertEqual(result.prunedCount, 0)
        let remaining = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(remaining.count, 2)
    }

    func testScanPersistsCatalogURLWithoutCallingStreamURL() async throws {
        let connectionId = UUID()
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let service = MockRemoteFileService(filesByDirectory: [
            "/": [
                mockVideo(path: "/movie.mkv", name: "Movie.2020.mkv", size: 500, modified: modified)
            ]
        ])

        let scanner = MediaScanner(modelContainer: container)
        let result = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forConnectionRoot(forceFullScan: false, connectionType: .webdav)
        )

        XCTAssertEqual(result.insertedItems.count, 1)
        XCTAssertEqual(service.streamURLCallCount, 0)
        XCTAssertTrue(PlaybackURLResolver.isPlaceholder(result.insertedItems[0].fileURL))
    }

    func testShallowRootProbesSeasonSubfoldersAndIdentifiesStrictTVEpisodes() async throws {
        let connectionId = UUID()
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let service = MockRemoteFileService(filesByDirectory: [
            "/": [
                RemoteFile(name: "有钱男与贫穷女 (2012)", path: "/有钱男与贫穷女 (2012)", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
                RemoteFile(name: "Inception (2010)", path: "/Inception (2010)", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
                RemoteFile(name: "TV", path: "/TV", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
                mockVideo(path: "/咒术回战第01集.mkv", name: "咒术回战第01集.mkv", size: 500, modified: modified),
            ],
            "/有钱男与贫穷女 (2012)": [
                RemoteFile(name: "Season 01", path: "/有钱男与贫穷女 (2012)/Season 01", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
                RemoteFile(name: "Season 00", path: "/有钱男与贫穷女 (2012)/Season 00", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
                RemoteFile(name: "ExtrasFolder", path: "/有钱男与贫穷女 (2012)/ExtrasFolder", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
            ],
            "/有钱男与贫穷女 (2012)/Season 01": [
                mockVideo(path: "/有钱男与贫穷女 (2012)/Season 01/b.mp4", name: "b.mp4", size: 200, modified: modified),
                mockVideo(path: "/有钱男与贫穷女 (2012)/Season 01/a.mkv", name: "a.mkv", size: 200, modified: modified),
                mockVideo(path: "/有钱男与贫穷女 (2012)/Season 01/sample.mkv", name: "sample.mkv", size: 20, modified: modified),
                RemoteFile(name: "nested", path: "/有钱男与贫穷女 (2012)/Season 01/nested", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
            ],
            "/有钱男与贫穷女 (2012)/Season 01/nested": [
                mockVideo(path: "/有钱男与贫穷女 (2012)/Season 01/nested/too-deep.mkv", name: "too-deep.mkv", size: 100, modified: modified),
            ],
            "/有钱男与贫穷女 (2012)/Season 00": [
                mockVideo(path: "/有钱男与贫穷女 (2012)/Season 00/sp.mkv", name: "sp.mkv", size: 150, modified: modified),
            ],
            "/有钱男与贫穷女 (2012)/ExtrasFolder": [
                mockVideo(path: "/有钱男与贫穷女 (2012)/ExtrasFolder/not-season.mkv", name: "not-season.mkv", size: 100, modified: modified),
            ],
            "/Inception (2010)": [
                mockVideo(path: "/Inception (2010)/random-name.mkv", name: "random-name.mkv", size: 900, modified: modified),
            ],
            "/TV": [
                RemoteFile(name: "Season 01", path: "/TV/Season 01", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
            ],
            "/TV/Season 01": [
                mockVideo(path: "/TV/Season 01/ignored.mkv", name: "ignored.mkv", size: 100, modified: modified),
            ],
        ])

        let scanner = MediaScanner(modelContainer: container)
        let result = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/",
            connectionId: connectionId,
            in: context,
            options: .forInitialShallowRoot(connectionType: .smb)
        )

        XCTAssertEqual(result.status, .completed)
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        let episodes = items.filter { $0.mediaType == .tvEpisode }.sorted(by: ScannedShowGrouping.episodeSortPredicate)
        let movies = items.filter { $0.mediaType == .movie }

        XCTAssertEqual(episodes.count, 3)
        XCTAssertEqual(episodes.map(\.seasonNumber), [0, 1, 1])
        XCTAssertEqual(episodes.map(\.episodeNumber), [1, 1, 2])
        XCTAssertEqual(episodes.map(\.originalFileName), ["sp.mkv", "a.mkv", "b.mp4"])
        XCTAssertTrue(episodes.allSatisfy { $0.showTitle == "有钱男与贫穷女" && $0.year == 2012 })
        XCTAssertEqual(ScannedShowGrouping.summaries(from: items).count, 1)

        XCTAssertEqual(movies.count, 2)
        XCTAssertTrue(movies.contains { $0.originalFileName == "咒术回战第01集.mkv" })
        XCTAssertTrue(movies.contains { $0.originalFileName == "random-name.mkv" })
        XCTAssertFalse(items.contains { $0.originalFileName == "too-deep.mkv" })
        XCTAssertFalse(items.contains { $0.originalFileName == "not-season.mkv" })
        XCTAssertFalse(items.contains { $0.originalFileName == "ignored.mkv" })
    }

    func testShallowRootDoesNotProbeNestedSeasonInsideSeasonFolder() async throws {
        let connectionId = UUID()
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let service = MockRemoteFileService(filesByDirectory: [
            "/TV/Show": [
                RemoteFile(name: "Season 01", path: "/TV/Show/Season 01", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
            ],
            "/TV/Show/Season 01": [
                mockVideo(path: "/TV/Show/Season 01/ep1.mkv", name: "ep1.mkv", size: 200, modified: modified),
                RemoteFile(name: "01", path: "/TV/Show/Season 01/01", size: 0, isDirectory: true, modifiedDate: nil, type: .directory),
            ],
            "/TV/Show/Season 01/01": [
                mockVideo(path: "/TV/Show/Season 01/01/nested.mkv", name: "nested.mkv", size: 100, modified: modified),
            ],
        ])

        let scanner = MediaScanner(modelContainer: container)
        _ = try await scanner.scanRemoteDirectory(
            service: service,
            path: "/TV/Show",
            connectionId: connectionId,
            in: context,
            options: .forInitialShallowRoot(connectionType: .smb)
        )

        let items = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.originalFileName, "ep1.mkv")
        XCTAssertEqual(items.first?.showTitle, "Show")
    }

    func testRemoteFileChangedDetectsContentVersion() {
        let item = MediaItem(title: "A", fileURL: URL(string: "file:///a.mkv")!, mediaType: .movie)
        item.originalFileName = "a.mkv"
        item.fileSize = 100
        item.remoteModifiedAt = Date(timeIntervalSince1970: 100)
        item.remoteContentVersion = "v1"

        let changed = RemoteFile(
            name: "a.mkv",
            path: "/a.mkv",
            size: 100,
            isDirectory: false,
            modifiedDate: Date(timeIntervalSince1970: 100),
            type: .video,
            contentVersion: "v2"
        )
        XCTAssertTrue(MediaItemFactory.remoteFileChanged(existing: item, file: changed, forceFullScan: false))
    }

    private func mockVideo(path: String, name: String, size: Int64, modified: Date) -> RemoteFile {
        RemoteFile(
            name: name,
            path: path,
            size: size,
            isDirectory: false,
            modifiedDate: modified,
            type: .video
        )
    }
}

private final class MockRemoteFileService: RemoteFileService {
    var type: ConnectionType = .webdav
    var isConnected = true
    var filesByDirectory: [String: [RemoteFile]]
    var failingPaths: Set<String> = []
    var streamURLCallCount = 0

    init(filesByDirectory: [String: [RemoteFile]], failingPaths: Set<String> = []) {
        self.filesByDirectory = filesByDirectory
        self.failingPaths = failingPaths
    }

    func connect(config: ConnectionConfig) async throws {
        isConnected = true
    }

    func disconnect() async {
        isConnected = false
    }

    func listDirectory(path: String) async throws -> [RemoteFile] {
        if failingPaths.contains(path) {
            throw NetworkError.transferFailed("mock list failure")
        }
        return filesByDirectory[path] ?? []
    }

    func streamURL(for file: RemoteFile) async throws -> URL {
        streamURLCallCount += 1
        return URL(string: "https://example.com\(file.path)")!
    }

    func download(file: RemoteFile, to localURL: URL, progress: @escaping (Double) -> Void) async throws {
        progress(1)
    }
}
