import XCTest
@testable import VanmoCore

final class PortraitPosterTests: XCTestCase {
    func testEpisodePrefersSeriesPosterURLOverEpisodePoster() {
        let episode = MediaItem(
            title: "Episode 3",
            fileURL: URL(string: "https://emby.example/Videos/ep3/stream")!,
            mediaType: .tvEpisode
        )
        let episodeStill = URL(string: "https://emby.example/Items/ep3/Images/Primary")!
        let seriesPoster = URL(string: "https://emby.example/Items/series1/Images/Primary")!
        let backdrop = URL(string: "https://emby.example/Items/ep3/Images/Backdrop/0")!

        episode.posterURL = episodeStill
        episode.backdropURL = backdrop
        XCTAssertEqual(episode.portraitPosterURL, episodeStill)

        episode.seriesPosterURL = seriesPoster
        XCTAssertEqual(episode.portraitPosterURL, seriesPoster)
    }

    func testMovieFallsBackFromPosterToBackdrop() {
        let movie = MediaItem(
            title: "Movie",
            fileURL: URL(fileURLWithPath: "/tmp/movie.mkv"),
            mediaType: .movie
        )
        XCTAssertNil(movie.portraitPosterURL)

        let backdrop = URL(fileURLWithPath: "/tmp/backdrop.jpg")
        movie.backdropURL = backdrop
        XCTAssertEqual(movie.portraitPosterURL, backdrop)

        let poster = URL(fileURLWithPath: "/tmp/poster.jpg")
        movie.posterURL = poster
        XCTAssertEqual(movie.portraitPosterURL, poster)
    }

    @MainActor
    func testServerMediaItemMapperPreservesSeriesPosterURL() {
        let seriesPoster = URL(string: "https://emby.example/Items/s1/Images/Primary")!
        let episodeThumb = URL(string: "https://emby.example/Items/e1/Images/Primary")!
        let serverItem = ServerMediaItem(
            serverId: "e1",
            title: "E01",
            mediaType: .tvEpisode,
            posterURL: episodeThumb,
            seriesPosterURL: seriesPoster,
            streamURL: URL(string: "https://emby.example/Videos/e1/stream")!,
            showTitle: "Show",
            seasonNumber: 1,
            episodeNumber: 1,
            seriesId: "s1"
        )

        let mapped = ServerMediaItemMapper.makeMediaItem(from: serverItem)
        XCTAssertEqual(mapped.posterURL, episodeThumb)
        XCTAssertEqual(mapped.seriesPosterURL, seriesPoster)
        XCTAssertEqual(mapped.portraitPosterURL, seriesPoster)
    }

    func testEmbyResumeEpisodeMapsSeriesPosterURL() throws {
        let json = """
        {
          "Items": [
            {
              "Id": "ep-42",
              "Name": "Pilot",
              "Type": "Episode",
              "SeriesId": "series-9",
              "SeriesName": "Dune: Prophecy",
              "SeriesPrimaryImageTag": "tag-series",
              "ParentLogoImageTag": "tag-logo",
              "ParentLogoItemId": "series-9",
              "ParentIndexNumber": 1,
              "IndexNumber": 1,
              "ImageTags": { "Primary": "tag-ep" },
              "UserData": { "PlaybackPositionTicks": 1200000000, "Played": false }
            }
          ],
          "TotalRecordCount": 1
        }
        """
        let data = Data(json.utf8)
        let page = try EmbyService.decodeServerItemsPage(
            from: data,
            baseURL: URL(string: "https://emby.local")!,
            apiPrefix: "emby/",
            token: "tok"
        )

        let item = try XCTUnwrap(page.items.first)
        XCTAssertEqual(item.mediaType, .tvEpisode)
        XCTAssertEqual(
            item.posterURL?.absoluteString,
            "https://emby.local/emby/Items/ep-42/Images/Primary?maxHeight=600&quality=90&api_key=tok"
        )
        XCTAssertEqual(
            item.seriesPosterURL?.absoluteString,
            "https://emby.local/emby/Items/series-9/Images/Primary?maxHeight=600&quality=90&api_key=tok"
        )
        XCTAssertEqual(
            item.logoURL?.absoluteString,
            "https://emby.local/emby/Items/series-9/Images/Logo?tag=tag-logo&maxHeight=300&quality=90&api_key=tok"
        )
    }

    func testEmbyResumeEpisodeLogoFallsBackToSeriesIdWhenParentLogoItemIdEmpty() throws {
        let json = """
        {
          "Items": [
            {
              "Id": "ep-43",
              "Name": "Episode 2",
              "Type": "Episode",
              "SeriesId": "series-10",
              "SeriesName": "Show",
              "ParentLogoImageTag": "tag-logo-2",
              "ParentLogoItemId": ""
            }
          ],
          "TotalRecordCount": 1
        }
        """
        let page = try EmbyService.decodeServerItemsPage(
            from: Data(json.utf8),
            baseURL: URL(string: "https://emby.local")!,
            apiPrefix: "emby/",
            token: "tok"
        )
        let item = try XCTUnwrap(page.items.first)
        XCTAssertEqual(
            item.logoURL?.absoluteString,
            "https://emby.local/emby/Items/series-10/Images/Logo?tag=tag-logo-2&maxHeight=300&quality=90&api_key=tok"
        )
    }

    func testEmbyResumeEpisodeMapsParentBackdropURLsWhenOwnBackdropMissing() throws {
        let json = """
        {
          "Items": [
            {
              "Id": "ep-44",
              "Name": "Episode 3",
              "Type": "Episode",
              "SeriesId": "series-11",
              "SeriesName": "Show",
              "ParentBackdropItemId": "series-11",
              "ParentBackdropImageTags": ["tag-bg-0", "tag-bg-1"]
            }
          ],
          "TotalRecordCount": 1
        }
        """
        let page = try EmbyService.decodeServerItemsPage(
            from: Data(json.utf8),
            baseURL: URL(string: "https://emby.local")!,
            apiPrefix: "emby/",
            token: "tok"
        )
        let item = try XCTUnwrap(page.items.first)
        XCTAssertEqual(
            item.backdropURL?.absoluteString,
            "https://emby.local/emby/Items/series-11/Images/Backdrop/0?tag=tag-bg-0&maxWidth=1920&quality=80&api_key=tok"
        )
        XCTAssertEqual(item.backdropURLs.count, 2)
    }

    func testEmbyResumeEpisodeBackdropFallsBackToSeriesIdWhenParentBackdropItemIdEmpty() throws {
        let json = """
        {
          "Items": [
            {
              "Id": "ep-45",
              "Name": "Episode 4",
              "Type": "Episode",
              "SeriesId": "series-12",
              "SeriesName": "Show",
              "ParentBackdropItemId": "",
              "ParentBackdropImageTags": ["tag-bg-series"]
            }
          ],
          "TotalRecordCount": 1
        }
        """
        let page = try EmbyService.decodeServerItemsPage(
            from: Data(json.utf8),
            baseURL: URL(string: "https://emby.local")!,
            apiPrefix: "emby/",
            token: "tok"
        )
        let item = try XCTUnwrap(page.items.first)
        XCTAssertEqual(
            item.backdropURL?.absoluteString,
            "https://emby.local/emby/Items/series-12/Images/Backdrop/0?tag=tag-bg-series&maxWidth=1920&quality=80&api_key=tok"
        )
    }

    func testEmbyResumeEpisodePrefersOwnBackdropOverParentBackdrop() throws {
        let json = """
        {
          "Items": [
            {
              "Id": "ep-46",
              "Name": "Episode 5",
              "Type": "Episode",
              "SeriesId": "series-13",
              "SeriesName": "Show",
              "BackdropImageTags": ["tag-ep-bg"],
              "ParentBackdropItemId": "series-13",
              "ParentBackdropImageTags": ["tag-series-bg"]
            }
          ],
          "TotalRecordCount": 1
        }
        """
        let page = try EmbyService.decodeServerItemsPage(
            from: Data(json.utf8),
            baseURL: URL(string: "https://emby.local")!,
            apiPrefix: "emby/",
            token: "tok"
        )
        let item = try XCTUnwrap(page.items.first)
        XCTAssertEqual(
            item.backdropURL?.absoluteString,
            "https://emby.local/emby/Items/ep-46/Images/Backdrop/0?tag=tag-ep-bg&maxWidth=1920&quality=80&api_key=tok"
        )
        XCTAssertEqual(item.backdropURLs.count, 1)
    }
}
