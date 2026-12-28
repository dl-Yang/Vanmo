import SwiftData
import XCTest
@testable import VanmoCore

final class FanartAndWikidataTests: XCTestCase {
    func testProjectAPIKeyIgnoresEmptyAndUnexpandedPlaceholder() {
        XCTAssertNil(FanartCredentialStore.resolveProjectAPIKey(in: [:]))
        XCTAssertNil(FanartCredentialStore.resolveProjectAPIKey(in: ["ProjectAPIKey": "  "]))
        XCTAssertNil(FanartCredentialStore.resolveProjectAPIKey(in: ["ProjectAPIKey": "$(VANMO_FANART_PROJECT_API_KEY)"]))
        XCTAssertEqual(
            FanartCredentialStore.resolveProjectAPIKey(in: ["ProjectAPIKey": "  abc123  "]),
            "abc123"
        )
    }

    func testPersonSlugNormalization() {
        XCTAssertEqual(FanartClient.personSlug(from: "Terry Pratchett"), "terry-pratchett")
        XCTAssertEqual(FanartClient.personSlug(from: "  Cillian   Murphy! "), "cillian-murphy")
        XCTAssertEqual(FanartClient.personSlug(from: "José Álvarez"), "jose-alvarez")
        XCTAssertNil(FanartClient.personSlug(from: "中文名"))
        XCTAssertNil(FanartClient.personSlug(from: String(repeating: "a", count: 192)))
    }

    func testFanartMovieV32UsesWikidataSourceAndSendsHeaders() async throws {
        actor RequestBox {
            var request: URLRequest?
            func set(_ req: URLRequest) { request = req }
        }
        let box = RequestBox()
        let json = """
        {
          "name": "Fight Club",
          "hdmovielogo": [
            {"id": "1", "url": "https://assets.fanart.tv/logo-en.png", "lang": "en", "likes": "5"},
            {"id": "2", "url": "https://assets.fanart.tv/logo-zh.png", "lang": "zh", "likes": "2"}
          ],
          "movieposter": [
            {"id": "3", "url": "https://assets.fanart.tv/poster-low.jpg", "lang": "zh", "likes": "1"},
            {"id": "4", "url": "https://assets.fanart.tv/poster-high.jpg", "lang": "zh", "likes": "9"}
          ],
          "moviebackground": [
            {"id": "5", "url": "https://assets.fanart.tv/bg1.jpg", "lang": "00", "likes": "10"}
          ]
        }
        """
        let client = FanartClient { request in
            await box.set(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), response)
        }

        let artwork = try await client.fetchMovieArtwork(
            id: "Q190050",
            source: .wikidata,
            projectAPIKey: "proj",
            personalAPIKey: "pers"
        )

        let capturedRequest = await box.request
        XCTAssertEqual(capturedRequest?.url?.path, "/v3.2/movies/Q190050")
        XCTAssertEqual(URLComponents(url: capturedRequest!.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "source" })?.value, "wikidata")
        XCTAssertEqual(capturedRequest?.value(forHTTPHeaderField: "api-key"), "proj")
        XCTAssertEqual(capturedRequest?.value(forHTTPHeaderField: "client-key"), "pers")
        XCTAssertEqual(artwork?.logoURL?.absoluteString, "https://assets.fanart.tv/logo-zh.png")
        XCTAssertEqual(artwork?.posterURL?.absoluteString, "https://assets.fanart.tv/poster-high.jpg")
        XCTAssertEqual(artwork?.backdropURLs.map(\.absoluteString), ["https://assets.fanart.tv/bg1.jpg"])
    }

    func testFanartTVV32ReturnsNilOn404() async throws {
        let client = FanartClient { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        }

        let artwork = try await client.fetchTVArtwork(
            id: "121361",
            source: .tvdb,
            projectAPIKey: "proj",
            personalAPIKey: nil
        )
        XCTAssertNil(artwork)
    }

    func testFanartPersonRetries429AndPicksApprovedFlatPortrait() async throws {
        actor Counter {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let counter = Counter()
        let json = """
        {
          "portraits": [
            {"style": "painted", "status": "removed", "url": "https://assets.fanart.tv/removed.webp"},
            {"style": "flat", "status": "approved", "url": "https://assets.fanart.tv/flat.webp"}
          ]
        }
        """
        let client = FanartClient(
            fetcher: { request in
                let call = await counter.next()
                if call == 1 {
                    let response = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "1"])!
                    return (Data(), response)
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), response)
            },
            sleeper: { _ in }
        )

        let url = try await client.fetchPersonPortraitURL(
            name: "Terry Pratchett",
            projectAPIKey: "proj",
            personalAPIKey: nil
        )
        XCTAssertEqual(url?.absoluteString, "https://assets.fanart.tv/flat.webp")
    }

    func testWikidataScoringAndEntityParsing() async throws {
        let searchJSON = """
        {
          "search": [
            {"id": "Q1", "label": "Inception", "description": "2010 film directed by Christopher Nolan"},
            {"id": "Q2", "label": "Inception", "description": "1998 song"}
          ]
        }
        """
        let mainEntityJSON = """
        {
          "entities": {
            "Q1": {
              "id": "Q1",
              "labels": {"zh-hans": {"language": "zh-hans", "value": "盗梦空间"}, "en": {"language": "en", "value": "Inception"}},
              "descriptions": {"zh-hans": {"language": "zh-hans", "value": "2010年科幻电影"}},
              "claims": {
                "P577": [{"mainsnak": {"datavalue": {"value": {"time": "+2010-07-16T00:00:00Z"}}}}],
                "P31": [{"mainsnak": {"datavalue": {"value": {"id": "Q11424"}}}}],
                "P4947": [{"mainsnak": {"datavalue": {"value": "27205"}}}],
                "P345": [{"mainsnak": {"datavalue": {"value": "tt1375666"}}}],
                "P136": [{"mainsnak": {"datavalue": {"value": {"id": "Q471839"}}}}],
                "P495": [{"mainsnak": {"datavalue": {"value": {"id": "Q30"}}}}],
                "P57": [{"mainsnak": {"datavalue": {"value": {"id": "Q25191"}}}}],
                "P161": [{
                  "mainsnak": {"datavalue": {"value": {"id": "Q38111"}}},
                  "qualifiers": {"P453": [{"datavalue": {"value": {"id": "Q999"}}}]}
                }]
              }
            }
          }
        }
        """
        let claimsJSON = """
        {"claims":{"P18":[{"mainsnak":{"datavalue":{"value":"Leonardo DiCaprio.jpg"}}}]}}
        """
        let typeEntityJSON = """
        {"entities":{"Q1":{"id":"Q1","claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q11424"}}}}],"P577":[{"mainsnak":{"datavalue":{"value":{"time":"+2010-07-16T00:00:00Z"}}}}]}}}}
        """
        let relatedJSON = """
        {
          "entities": {
            "Q471839": {"labels": {"zh-hans": {"language": "zh-hans", "value": "科幻片"}}},
            "Q30": {"labels": {"zh-hans": {"language": "zh-hans", "value": "美国"}}},
            "Q25191": {"labels": {"zh-hans": {"language": "zh-hans", "value": "克里斯托弗·诺兰"}}},
            "Q38111": {
              "labels": {"zh-hans": {"language": "zh-hans", "value": "莱昂纳多·迪卡普里奥"}, "en": {"language": "en", "value": "Leonardo DiCaprio"}}
            },
            "Q999": {"labels": {"zh-hans": {"language": "zh-hans", "value": "道姆·柯布"}}}
          }
        }
        """

        actor QueryRecorder {
            var urls: [URL] = []
            func append(_ url: URL) { urls.append(url) }
        }
        let recorder = QueryRecorder()
        let client = WikidataClient { request in
            let url = request.url!
            let query = url.query ?? ""
            await recorder.append(url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if query.contains("wbsearchentities") {
                return (Data(searchJSON.utf8), response)
            }
            if query.contains("wbgetentities"), query.contains("props=claims") {
                return (Data(typeEntityJSON.utf8), response)
            }
            if query.contains("wbgetclaims") {
                return (Data(claimsJSON.utf8), response)
            }
            if query.contains("ids=Q1") {
                return (Data(mainEntityJSON.utf8), response)
            }
            return (Data(relatedJSON.utf8), response)
        }

        let metadata = try await client.fetchMetadata(title: "Inception", year: 2010, isTV: false)
        let urls = await recorder.urls
        let queryMaps = urls.map { url in
            Dictionary(
                (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                    .map { ($0.name, $0.value ?? "") },
                uniquingKeysWith: { first, _ in first }
            )
        }
        let relatedEntityQuery = queryMaps.first { $0["action"] == "wbgetentities" && $0["props"] == "labels" }
        XCTAssertEqual(relatedEntityQuery?["props"], "labels")
        XCTAssertEqual(relatedEntityQuery?["languagefallback"], "1")
        XCTAssertEqual(relatedEntityQuery?["languages"], "zh-hans|zh-cn|zh-sg|zh|en")
        let claimsQuery = queryMaps.first { $0["action"] == "wbgetclaims" && $0["property"] == "P18" }
        XCTAssertEqual(claimsQuery?["entity"], "Q38111")
        XCTAssertEqual(claimsQuery?["property"], "P18")
        XCTAssertEqual(metadata?.qid, "Q1")
        XCTAssertEqual(metadata?.title, "盗梦空间")
        XCTAssertEqual(metadata?.originalTitle, "Inception")
        XCTAssertEqual(metadata?.overview, "2010年科幻电影")
        XCTAssertEqual(metadata?.year, 2010)
        XCTAssertEqual(metadata?.tmdbID, 27205)
        XCTAssertEqual(metadata?.imdbID, "tt1375666")
        XCTAssertEqual(metadata?.genres, ["科幻片"])
        XCTAssertEqual(metadata?.originCountries, ["美国"])
        XCTAssertEqual(metadata?.director, "克里斯托弗·诺兰")
        XCTAssertEqual(metadata?.cast.count, 1)
        XCTAssertEqual(metadata?.cast.first?.name, "莱昂纳多·迪卡普里奥")
        XCTAssertEqual(metadata?.cast.first?.englishName, "Leonardo DiCaprio")
        XCTAssertEqual(metadata?.cast.first?.role, "道姆·柯布")
        XCTAssertEqual(
            metadata?.cast.first?.imageURL?.absoluteString,
            "https://commons.wikimedia.org/wiki/Special:FilePath/Leonardo_DiCaprio.jpg?width=300"
        )
    }

    func testWikidataIgnoresNonEnglishFallbackForOriginalTitleAndEnglishName() async throws {
        let searchJSON = """
        {"search":[{"id":"Q1","label":"Rosetta","description":"1999 film"}]}
        """
        let mainJSON = """
        {"entities":{"Q1":{"id":"Q1","labels":{
          "zh-hans":{"language":"zh-hans","value":"罗塞塔"},
          "en":{"language":"fr","value":"Rosetta FR"}
        },"claims":{
          "P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q11424"}}}}],
          "P161":[{"mainsnak":{"datavalue":{"value":{"id":"Q99"}}}}]
        }}}}
        """
        let relatedJSON = """
        {"entities":{"Q99":{"labels":{
          "zh-hans":{"language":"zh-hans","value":"艾米莉·德奎恩"},
          "en":{"language":"fr","value":"Émilie Dequenne"}
        }}}}
        """
        let claimsJSON = #"{"claims":{}}"#
        let client = WikidataClient { request in
            let q = request.url?.query ?? ""
            let res = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if q.contains("wbsearchentities") { return (Data(searchJSON.utf8), res) }
            if q.contains("wbgetclaims") {
                return (Data(claimsJSON.utf8), res)
            }
            if q.contains("ids=Q1") { return (Data(mainJSON.utf8), res) }
            return (Data(relatedJSON.utf8), res)
        }

        let metadata = try await client.fetchMetadata(title: "Rosetta", year: 1999, isTV: false)
        XCTAssertEqual(metadata?.title, "罗塞塔")
        XCTAssertNil(metadata?.originalTitle)
        XCTAssertEqual(metadata?.cast.first?.name, "艾米莉·德奎恩")
        XCTAssertNil(metadata?.cast.first?.englishName)
    }

    func testWikidataStopsSubmittingPortraitClaimsWhenCancelled() async throws {
        let searchJSON = """
        {"search":[{"id":"Q1","label":"Inception","description":"2010 film"}]}
        """
        let claims = (1...10).map { i in
            #"{"mainsnak":{"datavalue":{"value":{"id":"Q\#(i + 100)"}}}}"#
        }.joined(separator: ",")
        let mainJSON = #"{"entities":{"Q1":{"id":"Q1","labels":{"en":{"language":"en","value":"Inception"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q11424"}}}}],"P161":[\#(claims)]}}}}"#
        let relatedEntries = (1...10).map { i in
            #""Q\#(i + 100)":{"labels":{"en":{"language":"en","value":"Actor \#(i)"}}}"#
        }.joined(separator: ",")
        let relatedJSON = #"{"entities":{\#(relatedEntries)}}"#

        actor ClaimTracker {
            var count = 0
            func record() { count += 1 }
        }
        let tracker = ClaimTracker()
        let client = WikidataClient { request in
            let q = request.url?.query ?? ""
            let res = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if q.contains("wbsearchentities") { return (Data(searchJSON.utf8), res) }
            if q.contains("ids=Q1") { return (Data(mainJSON.utf8), res) }
            if q.contains("wbgetclaims") {
                await tracker.record()
                try await Task.sleep(nanoseconds: 300_000_000)
                return (Data(#"{"claims":{}}"#.utf8), res)
            }
            return (Data(relatedJSON.utf8), res)
        }

        let task = Task {
            try await client.fetchMetadata(title: "Inception", year: 2010, isTV: false)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        _ = try? await task.value

        let claimsCount = await tracker.count
        XCTAssertLessThan(claimsCount, 10)
    }

    func testEnricherUsesWikidataPortraitOnlyAndSkipsFanartPeople() async throws {
        let searchJSON = """
        {"search":[{"id":"Q1","label":"Inception","description":"2010 film"}]}
        """
        let mainJSON = """
        {"entities":{"Q1":{"id":"Q1","labels":{"en":{"language":"en","value":"Inception"}},"claims":{
          "P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q11424"}}}}],
          "P4947":[{"mainsnak":{"datavalue":{"value":"27205"}}}],
          "P161":[{"mainsnak":{"datavalue":{"value":{"id":"Q38111"}}}}]
        }}}}
        """
        let relatedJSON = """
        {"entities":{"Q38111":{
          "labels":{"en":{"language":"en","value":"Leonardo DiCaprio"}}
        }}}
        """
        let claimsJSON = """
        {"claims":{"P18":[{"mainsnak":{"datavalue":{"value":"Leo.jpg"}}}]}}
        """
        let wikidata = WikidataClient { request in
            let q = request.url?.query ?? ""
            let res = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if q.contains("wbsearchentities") { return (Data(searchJSON.utf8), res) }
            if q.contains("wbgetclaims") {
                return (Data(claimsJSON.utf8), res)
            }
            if q.contains("ids=Q1") { return (Data(mainJSON.utf8), res) }
            return (Data(relatedJSON.utf8), res)
        }
        actor PathRecorder {
            var paths: [String] = []
            func append(_ path: String) { paths.append(path) }
        }
        let fanartPaths = PathRecorder()
        let fanart = FanartClient { request in
            await fanartPaths.append(request.url?.path ?? "")
            let body = #"{"movieposter":[{"url":"https://assets.fanart.tv/p.jpg","lang":"en","likes":"5"}]}"#
            let res = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), res)
        }

        let enricher = LibraryMetadataEnricher(wikidata: wikidata, fanart: fanart)
        let target = LibraryMetadataTarget(
            title: "Inception",
            year: 2010,
            isTV: false,
            tmdbID: nil,
            cacheKey: MetadataCacheKey(
                cacheKey: "server:test:1",
                serverId: "1",
                sourceConnectionId: nil,
                fileURLString: nil,
                tmdbID: nil
            ),
            fallbackPosterURL: URL(string: "file:///tmp/thumb.jpg"),
            fallbackBackdropURL: nil
        )
        let record = try await enricher.buildRecord(
            for: target,
            projectAPIKey: "proj",
            personalAPIKey: nil
        )

        let requestedPaths = await fanartPaths.paths
        XCTAssertFalse(requestedPaths.contains { $0.contains("/people/") })
        XCTAssertEqual(record?.source, .fanart)
        XCTAssertEqual(record?.posterRemoteURL?.absoluteString, "https://assets.fanart.tv/p.jpg")
        XCTAssertEqual(
            record?.castMembers.first?.profileRemoteURL?.absoluteString,
            "https://commons.wikimedia.org/wiki/Special:FilePath/Leo.jpg?width=300"
        )
    }

    func testWikidataScoringRequiresTitleMatchWithoutYear() {
        let unrelated = WikidataSearchResult(id: "Q99", label: "Unrelated", description: "2020 film")
        XCTAssertNil(WikidataClient.pickBestSearchCandidate([unrelated], queryTitle: "Inception", year: nil, isTV: false))

        let matched = WikidataSearchResult(id: "Q1", label: "Inception", description: "2010 film")
        XCTAssertEqual(WikidataClient.pickBestSearchCandidate([unrelated, matched], queryTitle: "Inception", year: nil, isTV: false)?.id, "Q1")
    }

    func testWikidataRejectsVideoGameMusicAndMismatchedMediaTypes() async throws {
        let searchJSON = """
        {"search":[
          {"id":"Q10","label":"Halo","description":"2001 video game"},
          {"id":"Q20","label":"Halo","description":"2008 song by Beyoncé"},
          {"id":"Q30","label":"Halo","description":"2022 television series"},
          {"id":"Q40","label":"Halo","description":"2012 film"}
        ]}
        """
        let movieEntityJSON = """
        {"entities":{"Q40":{"id":"Q40","labels":{"en":{"language":"en","value":"Halo"}},"claims":{
          "P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q11424"}}}}]
        }}}}
        """
        let tvEntityJSON = """
        {"entities":{"Q30":{"id":"Q30","labels":{"en":{"language":"en","value":"Halo"}},"claims":{
          "P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5398426"}}}}]
        }}}}
        """
        let disguisedGameSearch = """
        {"search":[{"id":"Q99","label":"Dune","description":"2021 film"}]}
        """
        let gameOnlySearch = """
        {"search":[{"id":"Q10","label":"Hades","description":"2020 video game"}]}
        """
        let client = WikidataClient { request in
            let q = request.url?.query ?? ""
            let res = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if q.contains("wbsearchentities") {
                if q.contains("search=Hades") { return (Data(gameOnlySearch.utf8), res) }
                if q.contains("search=Dune") { return (Data(disguisedGameSearch.utf8), res) }
                return (Data(searchJSON.utf8), res)
            }
            if q.contains("wbgetentities"), q.contains("props=claims") {
                let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                let id = items?.first(where: { $0.name == "ids" })?.value ?? ""
                let p31: String
                if id == "Q10" || id == "Q99" { p31 = "Q7889" }
                else if id == "Q20" { p31 = "Q7366" }
                else if id == "Q30" { p31 = "Q5398426" }
                else { p31 = "Q11424" }
                return (Data(#"{"entities":{"\#(id)":{"id":"\#(id)","claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"\#(p31)"}}}}]}}}}"#.utf8), res)
            }
            if q.contains("ids=Q30") { return (Data(tvEntityJSON.utf8), res) }
            return (Data(movieEntityJSON.utf8), res)
        }

        let movie = try await client.fetchMetadata(title: "Halo", year: nil, isTV: false)
        XCTAssertEqual(movie?.qid, "Q40")

        let tv = try await client.fetchMetadata(title: "Halo", year: 2022, isTV: true)
        XCTAssertEqual(tv?.qid, "Q30")

        let disguisedGame = try await client.fetchMetadata(title: "Dune", year: 2021, isTV: false)
        XCTAssertNil(disguisedGame)

        let game = try await client.fetchMetadata(title: "Hades", year: 2020, isTV: false)
        XCTAssertNil(game)

        XCTAssertFalse(WikidataClient.matchesExpectedInstanceQIDs(["Q11424", "Q7889"], isTV: false))
        XCTAssertLessThan(
            WikidataClient.scoreCandidate(
                WikidataSearchResult(id: "Q50", label: "Inception", description: "soundtrack album for the 2010 film"),
                queryTitle: "Inception",
                year: 2010,
                isTV: false
            ),
            5
        )
    }

    func testWikidataMatchesSimplifiedAliasAndTraditionalDescription() async throws {
        let searchJSON = """
        {"search":[
          {"id":"Q36963","label":"狩獵","match":{"type":"alias","language":"zh","text":"狩猎"},"description":"人類捕殺野生動物的活動"},
          {"id":"Q32303","label":"謊言的烙印","match":{"type":"alias","language":"zh","text":"狩猎"},"description":"2012年汤玛士·温德堡导演的丹麦电影"},
          {"id":"Q111601995","label":"獵戰","match":{"type":"alias","language":"zh","text":"狩猎"},"description":"2022年韩国电影"},
          {"id":"Q494929","label":"狩猎","match":{"type":"label","language":"zh","text":"狩猎"},"description":"1996年的電玩遊戲"},
          {"id":"Q21824921","label":"狩獵","match":{"type":"label","language":"zh-hans","text":"狩猎"},"description":"2016 film"}
        ]}
        """
        let mainJSON = """
        {"entities":{"Q32303":{"id":"Q32303","labels":{"zh-hans":{"language":"zh-hans","value":"狩猎"},"en":{"language":"en","value":"The Hunt"}},"claims":{
          "P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q11424"}}}}],
          "P4947":[{"mainsnak":{"datavalue":{"value":"103663"}}}]
        }}}}
        """
        actor SearchParamsBox {
            var uselangs: [String] = []
            var claimEntities: [String] = []
            func appendUselang(_ value: String) { uselangs.append(value) }
            func appendClaimEntity(_ value: String) { claimEntities.append(value) }
        }
        let box = SearchParamsBox()
        let client = WikidataClient { request in
            let q = request.url?.query ?? ""
            let res = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if q.contains("wbsearchentities") {
                let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                if let uselang = items?.first(where: { $0.name == "uselang" })?.value {
                    await box.appendUselang(uselang)
                }
                return (Data(searchJSON.utf8), res)
            }
            if q.contains("wbgetentities"), q.contains("props=claims") {
                let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                let entity = items?.first(where: { $0.name == "ids" })?.value ?? ""
                await box.appendClaimEntity(entity)
                let p31 = entity == "Q36963" ? "Q36963" : (entity == "Q494929" ? "Q7889" : "Q11424")
                return (Data(#"{"entities":{"\#(entity)":{"id":"\#(entity)","claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"\#(p31)"}}}}]}}}}"#.utf8), res)
            }
            return (Data(mainJSON.utf8), res)
        }

        let metadata = try await client.fetchMetadata(title: "狩猎", year: nil, isTV: false)
        let usedUselangs = await box.uselangs
        let checkedEntities = await box.claimEntities
        XCTAssertFalse(usedUselangs.isEmpty)
        XCTAssertTrue(usedUselangs.allSatisfy { $0 == "zh-hans" })
        XCTAssertFalse(checkedEntities.contains("Q494929"))
        XCTAssertEqual(metadata?.qid, "Q32303")
        XCTAssertEqual(metadata?.title, "狩猎")
        XCTAssertEqual(metadata?.tmdbID, 103663)
        XCTAssertLessThan(
            WikidataClient.scoreCandidate(
                WikidataSearchResult(id: "Q494929", label: "狩猎", description: "1996年的電玩遊戲"),
                queryTitle: "狩猎",
                year: nil,
                isTV: false
            ),
            0
        )
        XCTAssertEqual(
            WikidataClient.scoreCandidate(
                WikidataSearchResult(id: "Q60", label: "無關標題", description: "2020年电影", aliases: ["狩獵"]),
                queryTitle: "狩猎",
                year: nil,
                isTV: false
            ),
            10
        )
        XCTAssertEqual(
            WikidataClient.scoreCandidate(
                WikidataSearchResult(id: "Q61", label: "Other", description: "2020 film", match: WikidataSearchMatch(type: "description", language: "en", text: "狩猎")),
                queryTitle: "狩猎",
                year: nil,
                isTV: false
            ),
            4
        )
        XCTAssertEqual(
            WikidataClient.scoreCandidate(
                WikidataSearchResult(id: "Q62", label: "Other", description: "2020 film", aliases: ["猎"]),
                queryTitle: "狩猎",
                year: 2020,
                isTV: false
            ),
            8
        )
        XCTAssertEqual(
            WikidataClient.scoreCandidate(
                WikidataSearchResult(id: "Q63", label: "电玩王者", description: "关于电玩选手的2020年电影"),
                queryTitle: "电玩王者",
                year: 2020,
                isTV: false
            ),
            14
        )
        let tiedA = WikidataSearchResult(id: "QA", label: "狩猎", description: "2012年电影")
        let tiedB = WikidataSearchResult(id: "QB", label: "狩猎", description: "2016年电影")
        XCTAssertEqual(WikidataClient.rankedSearchCandidates([tiedA, tiedB], queryTitle: "狩猎", year: nil, isTV: false).first?.result.id, "QA")
        XCTAssertEqual(WikidataClient.rankedSearchCandidates([tiedB, tiedA], queryTitle: "狩猎", year: nil, isTV: false).first?.result.id, "QB")
    }

    func testFanartMoviePrefers4KAndStandardBackgroundsThenFallsBackToThumb() async throws {
        let withBgJSON = """
        {
          "movie4kbackground": [{"url": "https://assets.fanart.tv/bg-4k.jpg", "lang": "en", "likes": "1"}],
          "moviebackground": [{"url": "https://assets.fanart.tv/bg-hd.jpg", "lang": "zh", "likes": "50"}],
          "moviethumb": [{"url": "https://assets.fanart.tv/thumb.jpg", "lang": "zh", "likes": "99"}]
        }
        """
        let thumbOnlyJSON = """
        {
          "movieposter": [{"url": "https://assets.fanart.tv/poster.jpg", "lang": "en", "likes": "3"}],
          "moviethumb": [{"url": "https://assets.fanart.tv/thumb-only.jpg", "lang": "en", "likes": "5"}]
        }
        """
        let clientWithBg = FanartClient { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(withBgJSON.utf8), res)
        }
        let bgArtwork = try await clientWithBg.fetchMovieArtwork(id: "550", source: .tmdb, projectAPIKey: "k", personalAPIKey: nil)
        XCTAssertEqual(bgArtwork?.backdropURLs.map(\.absoluteString), [
            "https://assets.fanart.tv/bg-4k.jpg",
            "https://assets.fanart.tv/bg-hd.jpg"
        ])

        let clientThumbOnly = FanartClient { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(thumbOnlyJSON.utf8), res)
        }
        let thumbArtwork = try await clientThumbOnly.fetchMovieArtwork(id: "551", source: .tmdb, projectAPIKey: "k", personalAPIKey: nil)
        XCTAssertEqual(thumbArtwork?.posterURL?.absoluteString, "https://assets.fanart.tv/poster.jpg")
        XCTAssertEqual(thumbArtwork?.backdropURLs.map(\.absoluteString), ["https://assets.fanart.tv/thumb-only.jpg"])
    }

    func testFanartTVFallsBackToTVThumbWhenBackgroundMissing() async throws {
        let json = """
        {
          "tvposter": [{"url": "https://assets.fanart.tv/tv-poster.jpg", "lang": "en", "likes": "2"}],
          "tvthumb": [{"url": "https://assets.fanart.tv/tv-thumb.jpg", "lang": "en", "likes": "7"}]
        }
        """
        let client = FanartClient { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), res)
        }
        let artwork = try await client.fetchTVArtwork(id: "81189", source: .tvdb, projectAPIKey: "k", personalAPIKey: nil)
        XCTAssertEqual(artwork?.backdropURLs.map(\.absoluteString), ["https://assets.fanart.tv/tv-thumb.jpg"])
    }

    func testEnricherPreservesFallbackBackdropWhenFanartHasPosterOnly() async throws {
        let searchJSON = #"{"search":[{"id":"Q1","label":"Rosetta","description":"1999 film"}]}"#
        let mainJSON = #"{"entities":{"Q1":{"id":"Q1","labels":{"en":{"language":"en","value":"Rosetta"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q11424"}}}}],"P4947":[{"mainsnak":{"datavalue":{"value":"11489"}}}]}}}}"#
        let wikidata = WikidataClient { req in
            let q = req.url?.query ?? ""
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if q.contains("wbsearchentities") { return (Data(searchJSON.utf8), res) }
            return (Data(mainJSON.utf8), res)
        }
        let fanart = FanartClient { req in
            let body = #"{"movieposter":[{"url":"https://assets.fanart.tv/p.jpg","lang":"en","likes":"1"}]}"#
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), res)
        }
        let enricher = LibraryMetadataEnricher(wikidata: wikidata, fanart: fanart)
        let remoteFallbackBg = URL(string: "https://example.com/existing-bg.jpg")!
        let remoteTarget = LibraryMetadataTarget(
            title: "Rosetta",
            year: 1999,
            isTV: false,
            tmdbID: nil,
            cacheKey: MetadataCacheKey(
                cacheKey: "server:test:rosetta-remote",
                serverId: "rosetta",
                sourceConnectionId: nil,
                fileURLString: nil,
                tmdbID: nil
            ),
            fallbackPosterURL: nil,
            fallbackBackdropURL: remoteFallbackBg
        )
        let remoteRecord = try await enricher.buildRecord(for: remoteTarget, projectAPIKey: "proj", personalAPIKey: nil)
        XCTAssertEqual(remoteRecord?.posterRemoteURL?.absoluteString, "https://assets.fanart.tv/p.jpg")
        XCTAssertEqual(remoteRecord?.backdropRemoteURL, remoteFallbackBg)
        XCTAssertEqual(remoteRecord?.backdropRemoteURLs, [remoteFallbackBg])

        let localTarget = LibraryMetadataTarget(
            title: "Rosetta",
            year: 1999,
            isTV: false,
            tmdbID: nil,
            cacheKey: MetadataCacheKey(
                cacheKey: "server:test:rosetta-local",
                serverId: "rosetta",
                sourceConnectionId: nil,
                fileURLString: nil,
                tmdbID: nil
            ),
            fallbackPosterURL: URL(string: "file:///tmp/local-poster.jpg"),
            fallbackBackdropURL: URL(string: "file:///tmp/local-bg.jpg")
        )
        let localRecord = try await enricher.buildRecord(for: localTarget, projectAPIKey: "proj", personalAPIKey: nil)
        XCTAssertNil(localRecord?.backdropRemoteURL)
        XCTAssertTrue(localRecord?.backdropRemoteURLs.isEmpty ?? false)
    }

    func testMetadataCacheMergeReplacesBackdropURLAndClearsLocalPath() async throws {
        let cache = MetadataCache()
        let key = MetadataCacheKey(
            cacheKey: "server:bg-replace-test:\(UUID().uuidString)",
            serverId: "bg-replace",
            sourceConnectionId: nil,
            fileURLString: nil,
            tmdbID: 456
        )
        let original = MetadataCacheRecord(
            key: key,
            title: "Rosetta",
            backdropLocalPath: "images/old-bg.jpg",
            backdropRemoteURL: URL(string: "https://example.com/old-bg.jpg"),
            backdropRemoteURLs: [URL(string: "https://example.com/old-bg.jpg")!],
            source: .fanart
        )
        _ = try await cache.store(original)

        let updated = MetadataCacheRecord(
            key: key,
            title: "Rosetta",
            backdropLocalPath: nil,
            backdropRemoteURL: URL(string: "https://example.com/new-bg-1.jpg"),
            backdropRemoteURLs: [
                URL(string: "https://example.com/new-bg-1.jpg")!,
                URL(string: "https://example.com/new-bg-2.jpg")!
            ],
            source: .fanart
        )
        let merged = try await cache.store(updated)
        XCTAssertEqual(merged.backdropRemoteURL?.absoluteString, "https://example.com/new-bg-1.jpg")
        XCTAssertEqual(merged.backdropRemoteURLs.map(\.absoluteString), [
            "https://example.com/new-bg-1.jpg",
            "https://example.com/new-bg-2.jpg"
        ])
        XCTAssertNil(merged.backdropLocalPath)
    }

    func testCommonsThumbnailEncodesSpecialPathCharacters() {
        let url = WikidataClient.commonsThumbnailURL(fileName: "A & B+C.jpg")
        XCTAssertEqual(
            url?.absoluteString,
            "https://commons.wikimedia.org/wiki/Special:FilePath/A_%26_B%2BC.jpg?width=300"
        )
    }

    func testMetadataCacheMergePreservesExistingFieldsWhenPartialRefreshReturnsNil() async throws {
        let cache = MetadataCache()
        let key = MetadataCacheKey(
            cacheKey: "server:merge-test:\(UUID().uuidString)",
            serverId: "merge-test",
            sourceConnectionId: nil,
            fileURLString: nil,
            tmdbID: 123
        )
        let original = MetadataCacheRecord(
            key: key,
            title: "Inception",
            year: 2010,
            overview: "Existing overview",
            genres: ["Sci-Fi"],
            director: "Nolan",
            cast: ["Leo"],
            castMembers: [CachedCastMember(id: "Q38111", name: "Leo", role: "Cobb", profileLocalPath: "images/leo.jpg", profileRemoteURL: URL(string: "https://example.com/leo.jpg"))],
            originCountry: ["US"],
            tmdbID: 123,
            logoRemoteURL: URL(string: "https://example.com/logo.png"),
            backdropRemoteURL: URL(string: "https://example.com/bg.jpg"),
            backdropRemoteURLs: [URL(string: "https://example.com/bg.jpg")!],
            posterRemoteURL: URL(string: "https://example.com/poster.jpg"),
            source: .fanart
        )
        _ = try await cache.store(original)

        let partialRefresh = MetadataCacheRecord(
            key: key,
            title: "Inception",
            overview: nil,
            genres: [],
            director: nil,
            cast: [],
            castMembers: [],
            originCountry: [],
            tmdbID: nil,
            logoRemoteURL: nil,
            backdropRemoteURL: nil,
            backdropRemoteURLs: [],
            posterRemoteURL: URL(string: "https://example.com/new-poster.jpg"),
            source: .fanart
        )
        let merged = try await cache.store(partialRefresh)

        XCTAssertEqual(merged.overview, "Existing overview")
        XCTAssertEqual(merged.genres, ["Sci-Fi"])
        XCTAssertEqual(merged.director, "Nolan")
        XCTAssertEqual(merged.cast, ["Leo"])
        XCTAssertEqual(merged.castMembers.first?.profileLocalPath, "images/leo.jpg")
        XCTAssertEqual(merged.logoRemoteURL?.absoluteString, "https://example.com/logo.png")
        XCTAssertEqual(merged.backdropRemoteURL?.absoluteString, "https://example.com/bg.jpg")
        XCTAssertEqual(merged.posterRemoteURL?.absoluteString, "https://example.com/new-poster.jpg")
    }

    @MainActor
    func testEnricherApplyPersistsPosterBackdropAndMetadataToMediaItem() throws {
        let schema = Schema([MediaItem.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext

        let item = MediaItem(
            title: "狩猎",
            fileURL: URL(string: "vanmo://playback/test/hunt.mkv")!,
            mediaType: .movie,
            fileSize: 1024,
            duration: 6900
        )
        context.insert(item)
        try context.save()

        let key = MetadataCacheKey.from(item)
        let posterURL = URL(string: "https://assets.fanart.tv/hunt-poster.jpg")!
        let backdropURL = URL(string: "https://assets.fanart.tv/hunt-bg.jpg")!
        let logoURL = URL(string: "https://assets.fanart.tv/hunt-logo.png")!
        let record = MetadataCacheRecord(
            key: key,
            title: "狩猎",
            year: 2012,
            overview: "2012年丹麦电影",
            genres: ["剧情"],
            director: "托马斯·温特伯格",
            cast: ["麦斯·米科尔森"],
            originCountry: ["丹麦"],
            tmdbID: 103663,
            logoLocalPath: "images/hunt/logo.png",
            backdropLocalPath: "images/hunt/backdrop.jpg",
            logoRemoteURL: logoURL,
            backdropRemoteURL: backdropURL,
            backdropRemoteURLs: [backdropURL],
            posterRemoteURL: posterURL,
            source: .fanart
        )

        LibraryMetadataEnricher.apply(record: record, to: item)

        XCTAssertEqual(item.posterURL, posterURL)
        XCTAssertEqual(item.backdropURL, backdropURL)
        XCTAssertEqual(item.logoURL, logoURL)
        XCTAssertEqual(item.year, 2012)
        XCTAssertEqual(item.overview, "2012年丹麦电影")
        XCTAssertEqual(item.genres, ["剧情"])
        XCTAssertEqual(item.director, "托马斯·温特伯格")
        XCTAssertEqual(item.cast, ["麦斯·米科尔森"])
        XCTAssertEqual(item.originCountry, ["丹麦"])
        XCTAssertEqual(item.tmdbID, 103663)

        let partial = MetadataCacheRecord(key: key, title: "狩猎", posterRemoteURL: nil, source: .fanart)
        LibraryMetadataEnricher.apply(record: partial, to: item)
        XCTAssertEqual(item.posterURL, posterURL)

        let episodeStill = URL(string: "https://example.com/ep-still.jpg")!
        let episode = MediaItem(
            title: "EP1",
            fileURL: URL(string: "vanmo://playback/test/ep1.mkv")!,
            mediaType: .tvEpisode,
            fileSize: 1024,
            duration: 3600
        )
        episode.posterURL = episodeStill
        context.insert(episode)
        try context.save()
        LibraryMetadataEnricher.apply(record: record, to: episode)
        XCTAssertEqual(episode.posterURL, episodeStill)
        XCTAssertEqual(episode.seriesPosterURL, posterURL)

        let detached = MediaItem(
            title: "Detached",
            fileURL: URL(string: "vanmo://playback/test/detached.mkv")!,
            mediaType: .movie,
            fileSize: 1024,
            duration: 3600
        )
        LibraryMetadataEnricher.apply(record: record, to: detached)
        XCTAssertNil(detached.posterURL)
    }

    func testBuildOutcomeDistinguishesCleanNotFoundFromErrors() async throws {
        let key = MetadataCacheKey(
            cacheKey: "server:outcome-test:\(UUID().uuidString)",
            serverId: "outcome",
            sourceConnectionId: nil,
            fileURLString: nil,
            tmdbID: nil
        )
        let target = LibraryMetadataTarget(
            title: "Unknown Film",
            year: 2024,
            isTV: false,
            tmdbID: nil,
            cacheKey: key,
            fallbackPosterURL: nil,
            fallbackBackdropURL: nil
        )

        let emptyWikidata = WikidataClient { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"search":[]}"#.utf8), res)
        }
        let fanart404 = FanartClient { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (Data(), res)
        }
        let notFoundOutcome = try await LibraryMetadataEnricher(wikidata: emptyWikidata, fanart: fanart404)
            .buildOutcome(for: target, projectAPIKey: "proj", personalAPIKey: nil)
        if case .notFound = notFoundOutcome {
        } else {
            XCTFail("Expected .notFound for clean empty match")
        }

        let failingWikidata = WikidataClient { _ in
            throw URLError(.timedOut)
        }
        let errorOutcome = try await LibraryMetadataEnricher(wikidata: failingWikidata, fanart: fanart404)
            .buildOutcome(for: target, projectAPIKey: "proj", personalAPIKey: nil)
        if case .failed = errorOutcome {
        } else {
            XCTFail("Expected .failed when Wikidata encounters network error")
        }

        let targetWithTMDB = LibraryMetadataTarget(
            title: "Known TMDB",
            year: 2024,
            isTV: false,
            tmdbID: 12345,
            cacheKey: key,
            fallbackPosterURL: nil,
            fallbackBackdropURL: nil
        )
        let missingKeyOutcome = try await LibraryMetadataEnricher(wikidata: emptyWikidata, fanart: fanart404)
            .buildOutcome(for: targetWithTMDB, projectAPIKey: nil, personalAPIKey: nil)
        if case .failed = missingKeyOutcome {
        } else {
            XCTFail("Expected .failed when Fanart lookup is skipped due to missing API key")
        }
    }

    func testWikidataStripsTrailingYearAndValidatesReleaseYear() async throws {
        let (halfTitle, halfYear) = WikidataClient.stripTrailingYear(from: "Rich Man, Poor Woman (2012)")
        XCTAssertEqual(halfTitle, "Rich Man, Poor Woman")
        XCTAssertEqual(halfYear, 2012)
        let (fullTitle, fullYear) = WikidataClient.stripTrailingYear(from: "有钱男与贫穷女（2012）")
        XCTAssertEqual(fullTitle, "有钱男与贫穷女")
        XCTAssertEqual(fullYear, 2012)

        let searchJSON = """
        {"search":[
          {"id":"Q2018","label":"Rich Man, Poor Woman","description":"South Korean television series"},
          {"id":"Q626515","label":"Rich Man, Poor Woman","description":"Japanese television drama"}
        ]}
        """
        let entities: [String: String] = [
            "Q2018": #"{"id":"Q2018","labels":{"en":{"language":"en","value":"Rich Man, Poor Woman"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5398426"}}}}],"P580":[{"mainsnak":{"datavalue":{"value":{"time":"+2018-05-09T00:00:00Z"}}}}]}}"#,
            "Q626515": #"{"id":"Q626515","labels":{"zh-hans":{"language":"zh-hans","value":"RICH MAN, POOR WOMAN"},"en":{"language":"en","value":"Rich Man, Poor Woman"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5398426"}}}}],"P580":[{"mainsnak":{"datavalue":{"value":{"time":"+2012-07-09T00:00:00Z"}}}}]}}"#
        ]
        actor SearchRecorder {
            var queries: [String] = []
            func append(_ q: String) { queries.append(q) }
        }
        let recorder = SearchRecorder()
        let client = WikidataClient { req in
            let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let map = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if map["action"] == "wbsearchentities" {
                await recorder.append(map["search"] ?? "")
                return (Data(searchJSON.utf8), res)
            }
            let id = map["ids"] ?? ""
            return (Data(#"{"entities":{"\#(id)":\#(entities[id] ?? "{}")}}"#.utf8), res)
        }

        let resolved = try await client.fetchMetadata(title: "Rich Man, Poor Woman (2012)", year: nil, isTV: true)
        let sentQueries = await recorder.queries
        XCTAssertTrue(sentQueries.allSatisfy { $0 == "Rich Man, Poor Woman" })
        XCTAssertEqual(resolved?.qid, "Q626515")
        XCTAssertEqual(resolved?.year, 2012)

        let direct = try await client.fetchMetadata(title: "Q626515", year: nil, isTV: true)
        XCTAssertEqual(direct?.qid, "Q626515")
    }

    func testWikidataExternalIDLookupAndWikipediaFallback() async throws {
        actor RequestLog {
            var urls: [URL] = []
            func append(_ url: URL) { urls.append(url) }
        }
        let log = RequestLog()
        let client = WikidataClient { req in
            await log.append(req.url!)
            let host = req.url?.host ?? ""
            let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let map = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!

            if host == "www.wikidata.org", map["list"] == "search", map["srsearch"] == "haswbstatement:P4983=44792" {
                return (Data(#"{"query":{"search":[{"title":"Q626515"}]}}"#.utf8), res)
            }
            if host == "www.wikidata.org", map["action"] == "wbsearchentities" {
                return (Data(#"{"search":[]}"#.utf8), res)
            }
            if host == "ja.wikipedia.org", map["generator"] == "search" {
                return (Data(#"{"query":{"pages":{"1":{"index":1,"title":"リッチマン、プアウーマン","pageprops":{"wikibase_item":"Q626515"}}}}}"#.utf8), res)
            }
            if host.hasSuffix("wikipedia.org") {
                throw URLError(.timedOut)
            }
            if map["ids"] == "Q626515" {
                return (Data(#"{"entities":{"Q626515":{"id":"Q626515","labels":{"en":{"language":"en","value":"Rich Man, Poor Woman"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5398426"}}}}],"P580":[{"mainsnak":{"datavalue":{"value":{"time":"+2012-07-09T00:00:00Z"}}}}]}}}}"#.utf8), res)
            }
            return (Data(#"{"entities":{}}"#.utf8), res)
        }

        let byExternal = try await client.fetchMetadata(title: "Unknown Local Title", year: 2012, isTV: true, tmdbID: 44792)
        XCTAssertEqual(byExternal?.qid, "Q626515")

        let byWiki = try await client.fetchMetadata(title: "リッチマン、プアウーマン", year: 2012, isTV: true)
        XCTAssertEqual(byWiki?.qid, "Q626515")
        let recorded = await log.urls
        XCTAssertTrue(recorded.contains { $0.host == "ja.wikipedia.org" })
        XCTAssertEqual(WikidataClient.orderedSearchLanguages(for: "リッチマン、プアウーマン").first, "ja")
        XCTAssertEqual(WikidataClient.orderedSearchLanguages(for: "리치맨").first, "ko")
    }

    func testWikidataYearPriorityAndWikipediaRelevanceDefense() async throws {
        let searchJSON = """
        {"search":[
          {"id":"Q101","label":"Rich Man, Poor Woman","description":"Japanese television drama"},
          {"id":"Q102","label":"Rich Man, Poor Woman","description":"Japanese television drama"},
          {"id":"Q103","label":"Rich Man, Poor Woman","description":"Japanese television drama"},
          {"id":"Q104","label":"Rich Man, Poor Woman","description":"South Korean television series"}
        ]}
        """
        let entities: [String: String] = [
            "Q101": #"{"id":"Q101","labels":{"en":{"language":"en","value":"Rich Man, Poor Woman"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5398426"}}}}]}}"#,
            "Q102": #"{"id":"Q102","labels":{"en":{"language":"en","value":"Rich Man, Poor Woman"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5398426"}}}}],"P580":[{"mainsnak":{"datavalue":{"value":{"time":"+2013-01-01T00:00:00Z"}}}}]}}"#,
            "Q103": #"{"id":"Q103","labels":{"en":{"language":"en","value":"Rich Man, Poor Woman"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5398426"}}}}],"P580":[{"mainsnak":{"datavalue":{"value":{"time":"+2012-07-09T00:00:00Z"}}}}]}}"#,
            "Q104": #"{"id":"Q104","labels":{"en":{"language":"en","value":"Rich Man, Poor Woman"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5398426"}}}}],"P580":[{"mainsnak":{"datavalue":{"value":{"time":"+2018-05-09T00:00:00Z"}}}}]}}"#,
            "Q105": #"{"id":"Q105","labels":{"zh":{"language":"zh","value":"完全无关的电视剧"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5398426"}}}}],"P580":[{"mainsnak":{"datavalue":{"value":{"time":"+2012-01-01T00:00:00Z"}}}}]}}"#
        ]
        let priorityClient = WikidataClient { req in
            let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let map = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if map["action"] == "wbsearchentities" { return (Data(searchJSON.utf8), res) }
            let id = map["ids"] ?? ""
            return (Data(#"{"entities":{"\#(id)":\#(entities[id] ?? "{}")}}"#.utf8), res)
        }

        let exact = try await priorityClient.fetchMetadata(title: "Rich Man, Poor Woman", year: 2012, isTV: true)
        XCTAssertEqual(exact?.qid, "Q103")

        let nearOnlyClient = WikidataClient { req in
            let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let map = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if map["action"] == "wbsearchentities" {
                return (Data(#"{"search":[{"id":"Q102","label":"Rich Man, Poor Woman","description":"Japanese television drama"}]}"#.utf8), res)
            }
            let id = map["ids"] ?? ""
            return (Data(#"{"entities":{"\#(id)":\#(entities[id] ?? "{}")}}"#.utf8), res)
        }
        let near = try await nearOnlyClient.fetchMetadata(title: "Rich Man, Poor Woman", year: 2012, isTV: true, allowWikipediaFallback: false)
        XCTAssertEqual(near?.qid, "Q102")

        let mismatchClient = WikidataClient { req in
            let host = req.url?.host ?? ""
            let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let map = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if host == "www.wikidata.org", map["list"] == "search" {
                let sr = map["srsearch"] ?? ""
                if sr == "haswbstatement:P4947=27205" || sr == "haswbstatement:P345=tt1375666" {
                    return (Data(#"{"query":{"search":[{"title":"Q103"}]}}"#.utf8), res)
                }
                return (Data(#"{"query":{"search":[]}}"#.utf8), res)
            }
            if host == "www.wikidata.org", map["action"] == "wbsearchentities" {
                if map["search"] == "Remote Remake" {
                    return (Data(#"{"search":[{"id":"Q104","label":"Remote Remake","description":"television series"}]}"#.utf8), res)
                }
                return (Data(#"{"search":[]}"#.utf8), res)
            }
            if host == "zh.wikipedia.org" {
                return (Data(#"{"query":{"pages":{"1":{"index":1,"title":"完全无关的条目","pageprops":{"wikibase_item":"Q105"}}}}}"#.utf8), res)
            }
            if host.hasSuffix("wikipedia.org") {
                throw URLError(.timedOut)
            }
            let id = map["ids"] ?? ""
            if id == "Q103" {
                return (Data(#"{"entities":{"Q103":{"id":"Q103","labels":{"en":{"language":"en","value":"Inception"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q11424"}}}}]}}}}"#.utf8), res)
            }
            return (Data(#"{"entities":{"\#(id)":\#(entities[id] ?? "{}")}}"#.utf8), res)
        }

        let rejectedOld = try await mismatchClient.fetchMetadata(title: "Remote Remake", year: 2012, isTV: true, allowWikipediaFallback: false)
        XCTAssertNil(rejectedOld)

        let rejectedUnrelatedWiki = try await mismatchClient.fetchMetadata(title: "有钱男与贫穷女", year: 2012, isTV: true)
        XCTAssertNil(rejectedUnrelatedWiki)

        let byMovieTMDB = try await mismatchClient.fetchMetadata(title: "Any", year: nil, isTV: false, tmdbID: 27205)
        XCTAssertEqual(byMovieTMDB?.qid, "Q103")

        let byIMDb = try await mismatchClient.fetchMetadata(title: "Any", year: nil, isTV: false, imdbID: "tt1375666")
        XCTAssertEqual(byIMDb?.qid, "Q103")
    }

    func testMetadataCacheNotFoundFlagPersistsAndClearsOnStore() async throws {
        let cache = MetadataCache()
        let key = MetadataCacheKey(
            cacheKey: "server:notfound-flag:\(UUID().uuidString)",
            serverId: "notfound-flag",
            sourceConnectionId: nil,
            fileURLString: nil,
            tmdbID: nil
        )
        try await cache.markNotFound(for: key)
        let marked = await cache.isNotFound(for: key)
        XCTAssertTrue(marked)

        let record = MetadataCacheRecord(key: key, title: "Found Later", source: .fanart)
        _ = try await cache.store(record)
        let afterStore = await cache.isNotFound(for: key)
        XCTAssertFalse(afterStore)
    }

    @MainActor
    func testProgressiveLoaderSkipsAutoFetchForNotFoundUnlessForced() async throws {
        final class Counter: @unchecked Sendable {
            var count = 0
        }
        let counter = Counter()
        let loader = MediaDetailProgressiveLoader(
            loadCache: { _ in nil },
            isNotFound: { _ in true },
            loadMetadata: { _, _, _ in
                counter.count += 1
                return nil
            },
            loadSeasons: { _, _ in [] },
            loadCollections: { _, _ in [] },
            storeRecord: { $0 },
            scheduleArtwork: { _ in }
        )
        let item = MediaItem(
            title: "No Match",
            fileURL: URL(string: "vanmo://playback/test/nomatch.mkv")!,
            mediaType: .movie,
            fileSize: 10,
            duration: 60
        )

        for await _ in loader.updates(for: item, connection: nil, autoDownloadMetadata: true, force: false) {}
        XCTAssertEqual(counter.count, 0)

        for await _ in loader.updates(for: item, connection: nil, autoDownloadMetadata: true, force: true) {}
        XCTAssertEqual(counter.count, 1)
    }

    @MainActor
    func testHasResolvedMetadataIgnoresLocalThumbnailOnly() {
        let item = MediaItem(
            title: "Unmatched Local",
            fileURL: URL(string: "vanmo://playback/test/unmatched.mkv")!,
            mediaType: .movie,
            fileSize: 10,
            duration: 60
        )
        item.posterURL = URL(string: "file:///tmp/thumb.jpg")
        XCTAssertFalse(LibraryMetadataEnricher.hasResolvedMetadata(for: item, cachedRecordKeys: []))

        let key = MetadataCacheKey.from(item).cacheKey
        XCTAssertTrue(LibraryMetadataEnricher.hasResolvedMetadata(for: item, cachedRecordKeys: [key]))

        item.overview = "剧情简介"
        XCTAssertTrue(LibraryMetadataEnricher.hasResolvedMetadata(for: item, cachedRecordKeys: []))
    }
}
