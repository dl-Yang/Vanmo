import XCTest
@testable import VanmoCore

final class EmbyListingTests: XCTestCase {
    func testTitledVideoItemsArePlayableWithoutAnExtension() {
        for itemType in ["Movie", "Episode", "Video", "MusicVideo", "Trailer"] {
            XCTAssertEqual(
                EmbyService.remoteFileType(itemType: itemType, isFolder: false, path: nil, name: "Big Buck Bunny"),
                .video,
                itemType
            )
        }
    }

    func testFoldersStayDirectories() {
        XCTAssertEqual(
            EmbyService.remoteFileType(itemType: "Series", isFolder: true, path: nil, name: "Show"),
            .directory
        )
    }

    func testUnknownItemTypeFallsBackToPathThenName() {
        XCTAssertEqual(
            EmbyService.remoteFileType(itemType: "Unknown", isFolder: false, path: "/media/clip.mkv", name: "Clip"),
            .video
        )
        XCTAssertEqual(
            EmbyService.remoteFileType(itemType: "Unknown", isFolder: false, path: nil, name: "cover.jpg"),
            .image
        )
        XCTAssertEqual(
            EmbyService.remoteFileType(itemType: "Unknown", isFolder: false, path: "", name: "Notes"),
            .other
        )
    }

    func testEpisodePageTracksRawItemCountSeparatelyFromMappedItems() {
        let ep = EpisodeInfo(
            id: "ep1",
            title: "Pilot",
            seasonNumber: 1,
            episodeNumber: 1,
            duration: 1800,
            overview: nil,
            streamURL: URL(string: "https://emby.local/Videos/ep1/stream")!,
            backdropURL: nil
        )
        let pageWithDroppedSpecial = EpisodePage(items: [ep], totalRecordCount: 40, rawItemCount: 20)
        XCTAssertEqual(pageWithDroppedSpecial.items.count, 1)
        XCTAssertEqual(pageWithDroppedSpecial.rawItemCount, 20)
        XCTAssertEqual(pageWithDroppedSpecial.totalRecordCount, 40)

        let defaultPage = EpisodePage(items: [ep], totalRecordCount: 1)
        XCTAssertEqual(defaultPage.rawItemCount, 1)
    }
}
