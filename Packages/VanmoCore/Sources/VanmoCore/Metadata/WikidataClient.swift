import Foundation

public struct WikidataCastCredit: Sendable, Equatable {
    public let qid: String
    public let name: String
    public let englishName: String?
    public let role: String?
    public let imageURL: URL?

    public init(qid: String, name: String, englishName: String?, role: String?, imageURL: URL?) {
        self.qid = qid
        self.name = name
        self.englishName = englishName
        self.role = role
        self.imageURL = imageURL
    }
}

public struct WikidataMediaMetadata: Sendable, Equatable {
    public let qid: String
    public let title: String
    public let originalTitle: String?
    public let overview: String?
    public let year: Int?
    public let tmdbID: Int?
    public let imdbID: String?
    public let tvdbID: Int?
    public let genres: [String]
    public let originCountries: [String]
    public let director: String?
    public let cast: [WikidataCastCredit]

    public init(
        qid: String,
        title: String,
        originalTitle: String? = nil,
        overview: String? = nil,
        year: Int? = nil,
        tmdbID: Int? = nil,
        imdbID: String? = nil,
        tvdbID: Int? = nil,
        genres: [String] = [],
        originCountries: [String] = [],
        director: String? = nil,
        cast: [WikidataCastCredit] = []
    ) {
        self.qid = qid
        self.title = title
        self.originalTitle = originalTitle
        self.overview = overview
        self.year = year
        self.tmdbID = tmdbID
        self.imdbID = imdbID
        self.tvdbID = tvdbID
        self.genres = genres
        self.originCountries = originCountries
        self.director = director
        self.cast = cast
    }
}

public final class WikidataClient: Sendable {
    public typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let apiEndpoint = URL(string: "https://www.wikidata.org/w/api.php")!
    private static let userAgent = "Vanmo/1.0 (media-metadata-client)"
    private static let maxCastCount = 12
    private static let maxTypeValidationCandidates = 6
    static let movieInstanceQIDs: Set<String> = [
        "Q11424",    // film
        "Q24869",    // feature film
        "Q24862",    // short film
        "Q202866",   // animated film
        "Q29168811", // animated feature film
        "Q20650540", // anime film
        "Q506240",   // television film
        "Q93204",    // documentary film
        "Q1261214",  // concert film
    ]
    static let tvInstanceQIDs: Set<String> = [
        "Q5398426",   // television series
        "Q15416",     // television program
        "Q1259759",   // miniseries
        "Q581714",    // animated series
        "Q117467246", // animated television series
        "Q63952888",  // anime television series
        "Q526877",    // web series
    ]
    static let hardExcludedInstanceQIDs: Set<String> = [
        "Q7889",   // video game
        "Q482994", // album
        "Q7366",   // song
        "Q215380", // musical group
        "Q5",      // human
    ]
    static let excludedInstanceQIDs: Set<String> = hardExcludedInstanceQIDs.union([
        "Q105543609", // musical composition
        "Q207628",    // musical work
        "Q7725634",   // literary work
        "Q571",       // book
    ])
    private let fetcher: DataFetcher

    public init(session: URLSession = .shared) {
        self.fetcher = { request in
            try await session.data(for: request)
        }
    }

    init(fetcher: @escaping DataFetcher) {
        self.fetcher = fetcher
    }

    public func fetchMetadata(
        title: String,
        year: Int?,
        isTV: Bool,
        preferredLanguages: [String] = ["zh-hans", "zh-cn", "zh-sg", "zh", "en"]
    ) async throws -> WikidataMediaMetadata? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        guard let qid = try await searchEntityQID(
            title: trimmed,
            year: year,
            isTV: isTV,
            searchLanguages: ["zh", "en"]
        ) else {
            VanmoLogger.metadata.info("[MetadataFlow][Wikidata] no match title=\(trimmed, privacy: .public) year=\(year.map(String.init) ?? "nil", privacy: .public) isTV=\(isTV, privacy: .public)")
            return nil
        }

        return try await fetchEntityMetadata(
            qid: qid,
            isTV: isTV,
            preferredLanguages: preferredLanguages
        )
    }

    func searchEntityQID(
        title: String,
        year: Int?,
        isTV: Bool,
        searchLanguages: [String]
    ) async throws -> String? {
        var candidates: [WikidataSearchResult] = []
        var checkedQIDs = Set<String>()
        let orderedLanguages = searchLanguages.contains("zh")
            ? ["zh"] + searchLanguages.filter { $0 != "zh" }
            : searchLanguages

        for language in orderedLanguages {
            guard checkedQIDs.count < Self.maxTypeValidationCandidates else { break }
            try Task.checkCancellation()
            let queryItems = [
                URLQueryItem(name: "action", value: "wbsearchentities"),
                URLQueryItem(name: "search", value: title),
                URLQueryItem(name: "language", value: language),
                URLQueryItem(name: "uselang", value: "zh-hans"),
                URLQueryItem(name: "format", value: "json"),
                URLQueryItem(name: "limit", value: "8"),
            ]
            let data = try await sendGET(queryItems: queryItems)
            let response = try JSONDecoder().decode(WikidataSearchResponse.self, from: data)
            let batch = response.search ?? []
            candidates.append(contentsOf: batch)
            let ranked = Self.rankedSearchCandidates(candidates, queryTitle: title, year: year, isTV: isTV)
            VanmoLogger.metadata.info("[MetadataFlow][Wikidata] search title=\(title, privacy: .public) lang=\(language, privacy: .public) returned=\(batch.count, privacy: .public) ranked=\(ranked.count, privacy: .public)")

            if let accepted = try await firstMatchingQID(
                in: ranked.filter { $0.score >= 9 },
                isTV: isTV,
                checkedQIDs: &checkedQIDs
            ) {
                return accepted
            }
        }

        let ranked = Self.rankedSearchCandidates(candidates, queryTitle: title, year: year, isTV: isTV)
        if let accepted = try await firstMatchingQID(
            in: ranked,
            isTV: isTV,
            checkedQIDs: &checkedQIDs
        ) {
            return accepted
        }

        VanmoLogger.metadata.info("[MetadataFlow][Wikidata] searchDone title=\(title, privacy: .public) candidates=\(candidates.count, privacy: .public) selectedQID=none")
        return nil
    }

    private func firstMatchingQID(
        in ranked: [(result: WikidataSearchResult, score: Int)],
        isTV: Bool,
        checkedQIDs: inout Set<String>
    ) async throws -> String? {
        for candidate in ranked where checkedQIDs.count < Self.maxTypeValidationCandidates {
            try Task.checkCancellation()
            guard checkedQIDs.insert(candidate.result.id).inserted else { continue }
            let instanceQIDs = try await fetchInstanceOfQIDs(for: candidate.result.id)
            if Self.matchesExpectedInstanceQIDs(instanceQIDs, isTV: isTV) {
                VanmoLogger.metadata.info("[MetadataFlow][Wikidata] candidateAccepted qid=\(candidate.result.id, privacy: .public) isTV=\(isTV, privacy: .public) score=\(candidate.score, privacy: .public) p31=\(instanceQIDs.joined(separator: ","), privacy: .public)")
                return candidate.result.id
            }
            VanmoLogger.metadata.info("[MetadataFlow][Wikidata] candidateRejected qid=\(candidate.result.id, privacy: .public) isTV=\(isTV, privacy: .public) score=\(candidate.score, privacy: .public) p31=\(instanceQIDs.joined(separator: ","), privacy: .public)")
        }
        return nil
    }

    func fetchEntityMetadata(
        qid: String,
        isTV: Bool,
        preferredLanguages: [String]
    ) async throws -> WikidataMediaMetadata? {
        guard let entity = try await fetchEntities(ids: [qid], props: "labels|descriptions|claims", languages: preferredLanguages + ["en"])[qid] else {
            return nil
        }

        guard Self.matchesExpectedMediaType(claims: entity.claims, isTV: isTV) else {
            let p31 = Self.entityIDClaims("P31", in: entity.claims, limit: 8).joined(separator: ",")
            VanmoLogger.metadata.info("[MetadataFlow][Wikidata] rejectedType qid=\(qid, privacy: .public) isTV=\(isTV, privacy: .public) p31=\(p31, privacy: .public)")
            return nil
        }

        let title = Self.pickLocalizedValue(entity.labels, preferred: preferredLanguages) ?? qid
        let originalTitle = Self.englishLabelValue(in: entity.labels)
        let overview = Self.pickLocalizedValue(entity.descriptions, preferred: preferredLanguages)
        let year = Self.extractYear(from: entity.claims, isTV: isTV)

        let tmdbProperty = isTV ? "P4983" : "P4947"
        let tvdbProperty = isTV ? "P4835" : "P12196"
        let tmdbID = Self.firstStringClaim(tmdbProperty, in: entity.claims).flatMap(Int.init)
        let imdbID = Self.firstStringClaim("P345", in: entity.claims)
        let tvdbID = Self.firstStringClaim(tvdbProperty, in: entity.claims).flatMap(Int.init)

        let genreQIDs = Self.entityIDClaims("P136", in: entity.claims, limit: 8)
        let countryQIDs = Self.entityIDClaims("P495", in: entity.claims, limit: 4)
        let directorQIDs = Self.entityIDClaims("P57", in: entity.claims, limit: 3)
        let castClaims = Self.castClaims(in: entity.claims, limit: Self.maxCastCount)
        let roleQIDs = castClaims.compactMap(\.roleQID)

        let relatedIDs = Array(Set(genreQIDs + countryQIDs + directorQIDs + castClaims.map(\.personQID) + roleQIDs))
        let relatedEntities = relatedIDs.isEmpty
            ? [:]
            : try await fetchEntities(
                ids: relatedIDs,
                props: "labels",
                languages: preferredLanguages + ["en"]
            )

        let castImageURLs = await fetchPortraitURLs(for: castClaims.map(\.personQID))

        let genres = genreQIDs.compactMap { qid in
            Self.pickLocalizedValue(relatedEntities[qid]?.labels, preferred: preferredLanguages)
        }
        let countries = countryQIDs.compactMap { qid in
            Self.pickLocalizedValue(relatedEntities[qid]?.labels, preferred: preferredLanguages)
        }
        let directorNames = directorQIDs.compactMap { qid in
            Self.pickLocalizedValue(relatedEntities[qid]?.labels, preferred: preferredLanguages)
        }
        let director = directorNames.isEmpty ? nil : directorNames.joined(separator: ", ")

        let cast: [WikidataCastCredit] = castClaims.compactMap { claim -> WikidataCastCredit? in
            guard let person = relatedEntities[claim.personQID] else { return nil }
            guard let name = Self.pickLocalizedValue(person.labels, preferred: preferredLanguages) else { return nil }
            let englishName = Self.englishLabelValue(in: person.labels)
            let role = claim.roleQID.flatMap {
                Self.pickLocalizedValue(relatedEntities[$0]?.labels, preferred: preferredLanguages)
            }
            return WikidataCastCredit(
                qid: claim.personQID,
                name: name,
                englishName: englishName,
                role: role,
                imageURL: castImageURLs[claim.personQID]
            )
        }

        let p18Count = cast.filter { $0.imageURL != nil }.count
        VanmoLogger.metadata.info("[MetadataFlow][Wikidata] entity qid=\(qid, privacy: .public) title=\(title, privacy: .public) year=\(year.map(String.init) ?? "nil", privacy: .public) hasOverview=\(overview?.isEmpty == false, privacy: .public) tmdb=\(tmdbID.map(String.init) ?? "nil", privacy: .public) imdb=\(imdbID ?? "nil", privacy: .public) tvdb=\(tvdbID.map(String.init) ?? "nil", privacy: .public) genres=\(genres.count, privacy: .public) countries=\(countries.count, privacy: .public) hasDirector=\(director != nil, privacy: .public) cast=\(cast.count, privacy: .public) castWithP18=\(p18Count, privacy: .public)")

        return WikidataMediaMetadata(
            qid: qid,
            title: title,
            originalTitle: originalTitle,
            overview: overview,
            year: year,
            tmdbID: tmdbID,
            imdbID: imdbID,
            tvdbID: tvdbID,
            genres: genres,
            originCountries: countries,
            director: director,
            cast: cast
        )
    }

    private func fetchEntities(
        ids: [String],
        props: String,
        languages: [String]
    ) async throws -> [String: WikidataEntity] {
        let uniqueIDs = Array(Set(ids))
        var seenLanguages = Set<String>()
        let langParam = languages.filter { seenLanguages.insert($0).inserted }.joined(separator: "|")
        var result: [String: WikidataEntity] = [:]

        for start in stride(from: 0, to: uniqueIDs.count, by: 45) {
            let chunk = Array(uniqueIDs[start..<min(start + 45, uniqueIDs.count)])
            let data = try await sendGET(queryItems: [
                URLQueryItem(name: "action", value: "wbgetentities"),
                URLQueryItem(name: "ids", value: chunk.joined(separator: "|")),
                URLQueryItem(name: "props", value: props),
                URLQueryItem(name: "languages", value: langParam),
                URLQueryItem(name: "languagefallback", value: "1"),
                URLQueryItem(name: "format", value: "json"),
            ])
            let response = try JSONDecoder().decode(WikidataEntitiesResponse.self, from: data)
            for (key, value) in response.entities ?? [:] {
                result[key] = value
            }
        }
        return result
    }

    private func fetchPortraitURLs(for personQIDs: [String], maxConcurrent: Int = 4) async -> [String: URL] {
        guard !personQIDs.isEmpty else { return [:] }
        var urls: [String: URL] = [:]
        await withTaskGroup(of: (String, URL?).self) { group in
            var iterator = personQIDs.makeIterator()
            var active = 0

            func submit(_ qid: String) {
                group.addTask {
                    let url = try? await self.fetchPortraitURL(for: qid)
                    return (qid, url)
                }
            }

            while active < maxConcurrent, !Task.isCancelled, let qid = iterator.next() {
                submit(qid)
                active += 1
            }

            for await (qid, url) in group {
                active -= 1
                if let url {
                    urls[qid] = url
                }
                if !Task.isCancelled, let nextQID = iterator.next() {
                    submit(nextQID)
                    active += 1
                }
            }
        }
        return urls
    }

    private func fetchInstanceOfQIDs(for qid: String) async throws -> [String] {
        let data = try await sendGET(queryItems: [
            URLQueryItem(name: "action", value: "wbgetclaims"),
            URLQueryItem(name: "entity", value: qid),
            URLQueryItem(name: "property", value: "P31"),
            URLQueryItem(name: "format", value: "json"),
        ])
        let response = try JSONDecoder().decode(WikidataClaimsResponse.self, from: data)
        return Self.entityIDClaims("P31", in: response.claims, limit: 12)
    }

    private func fetchPortraitURL(for qid: String) async throws -> URL? {
        let data = try await sendGET(queryItems: [
            URLQueryItem(name: "action", value: "wbgetclaims"),
            URLQueryItem(name: "entity", value: qid),
            URLQueryItem(name: "property", value: "P18"),
            URLQueryItem(name: "format", value: "json"),
        ])
        let response = try JSONDecoder().decode(WikidataClaimsResponse.self, from: data)
        return Self.firstStringClaim("P18", in: response.claims).flatMap {
            Self.commonsThumbnailURL(fileName: $0)
        }
    }

    private func sendGET(queryItems: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(url: Self.apiEndpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = queryItems
        guard let url = components?.url else {
            throw NetworkError.invalidURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let action = queryItems.first(where: { $0.name == "action" })?.value ?? "unknown"
        let startedAt = CFAbsoluteTimeGetCurrent()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetcher(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch {
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            VanmoLogger.metadata.error("[MetadataFlow][Wikidata] requestFail action=\(action, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            throw error
        }
        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        if let http = response as? HTTPURLResponse {
            if !(200...299).contains(http.statusCode) {
                VanmoLogger.metadata.error("[MetadataFlow][Wikidata] httpError action=\(action, privacy: .public) status=\(http.statusCode, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
                throw NetworkError.transferFailed("Wikidata HTTP \(http.statusCode)")
            }
            VanmoLogger.metadata.info("[MetadataFlow][Wikidata] httpOK action=\(action, privacy: .public) status=\(http.statusCode, privacy: .public) bytes=\(data.count, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
        }
        return data
    }

    static func commonsThumbnailURL(fileName: String, width: Int = 300) -> URL? {
        let normalized = fileName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
        guard !normalized.isEmpty else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "&+?=#%")
        guard let encoded = normalized.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return URL(string: "https://commons.wikimedia.org/wiki/Special:FilePath/\(encoded)?width=\(width)")
    }

    static func pickBestSearchCandidate(
        _ candidates: [WikidataSearchResult],
        queryTitle: String,
        year: Int?,
        isTV: Bool
    ) -> WikidataSearchResult? {
        rankedSearchCandidates(candidates, queryTitle: queryTitle, year: year, isTV: isTV).first?.result
    }

    static func rankedSearchCandidates(
        _ candidates: [WikidataSearchResult],
        queryTitle: String,
        year: Int?,
        isTV: Bool
    ) -> [(result: WikidataSearchResult, score: Int)] {
        let minimumScore = year == nil ? 6 : 5
        var seen = Set<String>()
        var scored: [(index: Int, result: WikidataSearchResult, score: Int)] = []
        for (index, candidate) in candidates.enumerated() where seen.insert(candidate.id).inserted {
            let score = scoreCandidate(candidate, queryTitle: queryTitle, year: year, isTV: isTV)
            if score >= minimumScore {
                scored.append((index, candidate, score))
            }
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
            .map { ($0.result, $0.score) }
    }

    static func matchesExpectedInstanceQIDs(_ instanceQIDs: [String], isTV: Bool) -> Bool {
        if instanceQIDs.contains(where: hardExcludedInstanceQIDs.contains) {
            return false
        }
        let allowed = isTV ? tvInstanceQIDs : movieInstanceQIDs
        return instanceQIDs.contains { allowed.contains($0) }
    }

    static func matchesExpectedMediaType(claims: [String: [WikidataClaim]]?, isTV: Bool) -> Bool {
        let instanceQIDs = entityIDClaims("P31", in: claims, limit: 12)
        if instanceQIDs.contains(where: hardExcludedInstanceQIDs.contains) {
            return false
        }
        if matchesExpectedInstanceQIDs(instanceQIDs, isTV: isTV) {
            return true
        }
        if instanceQIDs.contains(where: excludedInstanceQIDs.contains) {
            return false
        }
        if isTV {
            return firstStringClaim("P4983", in: claims) != nil
                || firstStringClaim("P4835", in: claims) != nil
        }
        return firstStringClaim("P4947", in: claims) != nil
    }

    static func scoreCandidate(
        _ candidate: WikidataSearchResult,
        queryTitle: String,
        year: Int?,
        isTV: Bool
    ) -> Int {
        let desc = normalizeForMatching(candidate.description ?? "")
        let target = normalizeForMatching(queryTitle)
        let matchTitle: String? = {
            guard let match = candidate.match else { return nil }
            let type = match.type?.lowercased()
            guard type == "label" || type == "alias" else { return nil }
            return match.text
        }()
        let candidateTitles: [String] = [candidate.label, matchTitle]
            .compactMap { $0 }
            + (candidate.aliases ?? [])
        let normalizedTitles = candidateTitles
            .map(normalizeForMatching)
            .filter { !$0.isEmpty }
        let tvKeywords = ["television", "tv series", "tv show", "drama series", "animated series", "miniseries", "sitcom", "web series", "电视剧", "电视连续剧", "剧集", "连续剧", "网络剧", "动画剧", "迷你剧", "情景喜剧", "动漫"]
        let movieKeywords = ["film", "movie", "feature film", "animated film", "anime film", "电影", "影片", "动画电影", "动画片"]
        let strongNonMediaKeywords = ["video game", "computer game", "mobile game", "soundtrack", "album", "song", "single", "电子游戏", "电玩游戏", "原声带", "专辑", "歌曲", "单曲"]
        let weakNonMediaKeywords = ["band", "musical group", "musician", "singer", "novel", "book", "manga", "comic", "电玩", "游戏", "乐队", "歌手", "小说", "书籍", "漫画"]
        let isExplicitAnimeFilm = desc.contains("anime film") || desc.contains("animated film") || desc.contains("动画电影")
        let matchesMovie = movieKeywords.contains(where: desc.contains)
        let matchesTV = !isExplicitAnimeFilm && (tvKeywords.contains(where: desc.contains) || (desc.contains("anime") && !matchesMovie))

        var score = 0
        if !target.isEmpty {
            if normalizedTitles.contains(target) {
                score += 6
            } else if target.count >= 2, normalizedTitles.contains(where: { $0.count >= 2 && ($0.contains(target) || target.contains($0)) }) {
                score += 3
            }
        }
        if isTV {
            if matchesTV { score += 4 }
            if matchesMovie, !matchesTV { score -= 2 }
        } else {
            if matchesMovie { score += 4 }
            if matchesTV, !matchesMovie { score -= 2 }
        }
        if strongNonMediaKeywords.contains(where: desc.contains) {
            score -= 10
        } else if weakNonMediaKeywords.contains(where: desc.contains), !matchesTV, !matchesMovie {
            score -= 10
        }

        if let year {
            let yearString = String(year)
            if desc.contains(yearString) {
                score += 4
            } else if desc.contains(String(year - 1)) || desc.contains(String(year + 1)) {
                score += 1
            }
        }
        return score
    }

    private static let traditionalToSimplifiedTransform = StringTransform("Traditional-Simplified")

    static func normalizeForMatching(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let simplified = trimmed.applyingTransform(traditionalToSimplifiedTransform, reverse: false) ?? trimmed
        return simplified.lowercased()
    }

    static func pickLocalizedValue(
        _ dictionary: [String: WikidataLangValue]?,
        preferred: [String]
    ) -> String? {
        guard let dictionary, !dictionary.isEmpty else { return nil }
        for lang in preferred {
            if let value = dictionary[lang]?.value.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        for key in dictionary.keys.sorted() {
            if let value = dictionary[key]?.value.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    static func englishLabelValue(in labels: [String: WikidataLangValue]?) -> String? {
        guard let entry = labels?["en"] else { return nil }
        if let language = entry.language, language != "en" {
            return nil
        }
        let trimmed = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func extractYear(from claims: [String: [WikidataClaim]]?, isTV: Bool) -> Int? {
        let keys = isTV ? ["P580", "P577"] : ["P577", "P580"]
        for key in keys {
            guard let timeString = firstTimeClaim(key, in: claims) else { continue }
            let digits = timeString.trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
            if digits.count >= 4, let year = Int(digits.prefix(4)), year > 1880, year < 2200 {
                return year
            }
        }
        return nil
    }

    private static func firstStringClaim(_ property: String, in claims: [String: [WikidataClaim]]?) -> String? {
        guard let list = claims?[property] else { return nil }
        for claim in list {
            if case .string(let value)? = claim.mainsnak?.datavalue?.value {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func firstTimeClaim(_ property: String, in claims: [String: [WikidataClaim]]?) -> String? {
        guard let list = claims?[property] else { return nil }
        for claim in list {
            if case .time(let value)? = claim.mainsnak?.datavalue?.value {
                return value.time
            }
        }
        return nil
    }

    private static func entityIDClaims(_ property: String, in claims: [String: [WikidataClaim]]?, limit: Int) -> [String] {
        guard let list = claims?[property] else { return [] }
        var ids: [String] = []
        ids.reserveCapacity(min(list.count, limit))
        for claim in list where claim.rank != "deprecated" {
            if case .entityID(let value)? = claim.mainsnak?.datavalue?.value, let id = value.id {
                if !ids.contains(id) {
                    ids.append(id)
                }
                if ids.count >= limit { break }
            }
        }
        return ids
    }

    private static func castClaims(in claims: [String: [WikidataClaim]]?, limit: Int) -> [(personQID: String, roleQID: String?)] {
        guard let list = claims?["P161"] else { return [] }
        var result: [(String, String?)] = []
        var seen = Set<String>()
        for claim in list {
            guard case .entityID(let value)? = claim.mainsnak?.datavalue?.value,
                  let personID = value.id,
                  seen.insert(personID).inserted else {
                continue
            }
            var roleID: String?
            if let roleSnaks = claim.qualifiers?["P453"] {
                for snak in roleSnaks {
                    if case .entityID(let roleValue)? = snak.datavalue?.value, let id = roleValue.id {
                        roleID = id
                        break
                    }
                }
            }
            result.append((personID, roleID))
            if result.count >= limit { break }
        }
        return result
    }
}

struct WikidataSearchResponse: Decodable {
    let search: [WikidataSearchResult]?
}

struct WikidataSearchMatch: Decodable, Sendable {
    let type: String?
    let language: String?
    let text: String?
}

struct WikidataSearchResult: Decodable, Sendable {
    let id: String
    let label: String?
    let description: String?
    let match: WikidataSearchMatch?
    let aliases: [String]?

    init(
        id: String,
        label: String?,
        description: String?,
        match: WikidataSearchMatch? = nil,
        aliases: [String]? = nil
    ) {
        self.id = id
        self.label = label
        self.description = description
        self.match = match
        self.aliases = aliases
    }
}

struct WikidataEntitiesResponse: Decodable {
    let entities: [String: WikidataEntity]?
}

struct WikidataClaimsResponse: Decodable {
    let claims: [String: [WikidataClaim]]?
}

struct WikidataEntity: Decodable {
    let id: String?
    let labels: [String: WikidataLangValue]?
    let descriptions: [String: WikidataLangValue]?
    let claims: [String: [WikidataClaim]]?
}

struct WikidataLangValue: Decodable {
    let language: String?
    let value: String
}

struct WikidataClaim: Decodable {
    let rank: String?
    let mainsnak: WikidataSnak?
    let qualifiers: [String: [WikidataSnak]]?
}

struct WikidataSnak: Decodable {
    let datavalue: WikidataDataValue?
}

struct WikidataDataValue: Decodable {
    let value: WikidataValue?
}

enum WikidataValue: Decodable {
    case string(String)
    case entityID(WikidataEntityID)
    case time(WikidataTime)
    case other

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let entityID = try? container.decode(WikidataEntityID.self), entityID.id != nil {
            self = .entityID(entityID)
        } else if let timeValue = try? container.decode(WikidataTime.self), timeValue.time != nil {
            self = .time(timeValue)
        } else {
            self = .other
        }
    }
}

struct WikidataEntityID: Decodable {
    let id: String?
}

struct WikidataTime: Decodable {
    let time: String?
}
