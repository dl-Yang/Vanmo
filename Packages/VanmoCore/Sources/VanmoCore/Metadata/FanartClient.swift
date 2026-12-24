import Foundation

public struct FanartArtwork: Sendable, Equatable {
    public let posterURL: URL?
    public let logoURL: URL?
    public let backdropURLs: [URL]

    public init(posterURL: URL? = nil, logoURL: URL? = nil, backdropURLs: [URL] = []) {
        self.posterURL = posterURL
        self.logoURL = logoURL
        self.backdropURLs = backdropURLs
    }

    public var isEmpty: Bool {
        posterURL == nil && logoURL == nil && backdropURLs.isEmpty
    }
}

public enum FanartIDSource: String, Sendable {
    case tmdb
    case imdb
    case tvdb
    case wikidata
}

public final class FanartClient: Sendable {
    public typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    public typealias Sleeper = @Sendable (TimeInterval) async throws -> Void

    private static let baseURL = URL(string: "https://webservice.fanart.tv/v3.2")!
    private static let maxRateLimitRetries = 2
    private let fetcher: DataFetcher
    private let sleeper: Sleeper

    public init(session: URLSession = .shared) {
        self.fetcher = { request in
            try await session.data(for: request)
        }
        self.sleeper = { seconds in
            let clamped = max(seconds, 0.2)
            try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
        }
    }

    init(fetcher: @escaping DataFetcher, sleeper: @escaping Sleeper = { _ in }) {
        self.fetcher = fetcher
        self.sleeper = sleeper
    }

    public func fetchMovieArtwork(
        id: String,
        source: FanartIDSource,
        projectAPIKey: String?,
        personalAPIKey: String?,
        preferredLanguages: [String] = ["zh", "cn", "en", "00"]
    ) async throws -> FanartArtwork? {
        guard let data = try await sendGET(
            path: "movies/\(id)",
            queryItems: [URLQueryItem(name: "source", value: source.rawValue)],
            projectAPIKey: projectAPIKey,
            personalAPIKey: personalAPIKey
        ) else {
            return nil
        }

        let response = try JSONDecoder().decode(FanartMovieResponse.self, from: data)
        let poster = Self.pickBestURL(from: response.movieposter, preferredLanguages: preferredLanguages)
        let logo = Self.pickBestURL(from: response.hdmovielogo, preferredLanguages: preferredLanguages)
            ?? Self.pickBestURL(from: response.movielogo, preferredLanguages: preferredLanguages)
        let backdrops = Self.pickBackdrops(
            backgrounds: response.moviebackground,
            backgrounds4K: response.movie4kbackground,
            thumbs: response.moviethumb,
            preferredLanguages: preferredLanguages,
            limit: 5
        )
        let artwork = FanartArtwork(posterURL: poster, logoURL: logo, backdropURLs: backdrops)
        VanmoLogger.metadata.info("[MetadataFlow][Fanart] movieParsed id=\(id, privacy: .public) source=\(source.rawValue, privacy: .public) hasPoster=\(poster != nil, privacy: .public) hasLogo=\(logo != nil, privacy: .public) backdrops=\(backdrops.count, privacy: .public) rawBg=\(response.moviebackground?.count ?? 0, privacy: .public) raw4kBg=\(response.movie4kbackground?.count ?? 0, privacy: .public) rawThumb=\(response.moviethumb?.count ?? 0, privacy: .public)")
        return artwork.isEmpty ? nil : artwork
    }

    public func fetchTVArtwork(
        id: String,
        source: FanartIDSource,
        projectAPIKey: String?,
        personalAPIKey: String?,
        preferredLanguages: [String] = ["zh", "cn", "en", "00"]
    ) async throws -> FanartArtwork? {
        guard let data = try await sendGET(
            path: "tv/\(id)",
            queryItems: [URLQueryItem(name: "source", value: source.rawValue)],
            projectAPIKey: projectAPIKey,
            personalAPIKey: personalAPIKey
        ) else {
            return nil
        }

        let response = try JSONDecoder().decode(FanartTVResponse.self, from: data)
        let poster = Self.pickBestURL(from: response.tvposter, preferredLanguages: preferredLanguages)
        let logo = Self.pickBestURL(from: response.hdtvlogo, preferredLanguages: preferredLanguages)
            ?? Self.pickBestURL(from: response.clearlogo, preferredLanguages: preferredLanguages)
        let backdrops = Self.pickBackdrops(
            backgrounds: response.showbackground,
            backgrounds4K: response.show4kbackground,
            thumbs: response.tvthumb,
            preferredLanguages: preferredLanguages,
            limit: 5
        )
        let artwork = FanartArtwork(posterURL: poster, logoURL: logo, backdropURLs: backdrops)
        VanmoLogger.metadata.info("[MetadataFlow][Fanart] tvParsed id=\(id, privacy: .public) source=\(source.rawValue, privacy: .public) hasPoster=\(poster != nil, privacy: .public) hasLogo=\(logo != nil, privacy: .public) backdrops=\(backdrops.count, privacy: .public) rawBg=\(response.showbackground?.count ?? 0, privacy: .public) raw4kBg=\(response.show4kbackground?.count ?? 0, privacy: .public) rawThumb=\(response.tvthumb?.count ?? 0, privacy: .public)")
        return artwork.isEmpty ? nil : artwork
    }

    public func fetchPersonPortraitURL(
        name: String,
        projectAPIKey: String?,
        personalAPIKey: String?
    ) async throws -> URL? {
        guard let slug = Self.personSlug(from: name) else {
            VanmoLogger.metadata.info("[MetadataFlow][Fanart] personSkip reason=invalidSlug name=\(name, privacy: .public)")
            return nil
        }
        guard let data = try await sendGET(
            path: "people/\(slug)",
            queryItems: [],
            projectAPIKey: projectAPIKey,
            personalAPIKey: personalAPIKey
        ) else {
            return nil
        }
        let url = Self.parsePersonPortraitURL(from: data)
        VanmoLogger.metadata.info("[MetadataFlow][Fanart] personParsed slug=\(slug, privacy: .public) hit=\(url != nil, privacy: .public)")
        return url
    }

    public static func personSlug(from name: String) -> String? {
        let folded = name
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        var slug = ""
        var previousWasHyphen = true
        for scalar in folded.unicodeScalars {
            if scalar.isASCII && ((scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57)) {
                slug.unicodeScalars.append(scalar)
                previousWasHyphen = false
            } else if !previousWasHyphen {
                slug.append("-")
                previousWasHyphen = true
            }
        }
        while slug.hasSuffix("-") {
            slug.removeLast()
        }
        guard !slug.isEmpty, slug.count <= 191 else {
            return nil
        }
        return slug
    }

    static func parsePersonPortraitURL(from data: Data) -> URL? {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(FanartPersonResponse.self, from: data) {
            if let direct = envelope.url.flatMap(Self.sanitizedURL) {
                return direct
            }
            if let portraits = envelope.portraits {
                let approved = portraits.filter { $0.status == nil || $0.status?.lowercased() == "approved" }
                if let flat = approved.first(where: { $0.style?.lowercased() == "flat" }),
                   let url = flat.url.flatMap(Self.sanitizedURL) {
                    return url
                }
                for item in approved {
                    if let url = item.url.flatMap(Self.sanitizedURL) {
                        return url
                    }
                }
            }
        }
        if let portraits = try? decoder.decode([FanartPersonPortrait].self, from: data) {
            let approved = portraits.filter { $0.status == nil || $0.status?.lowercased() == "approved" }
            if let flat = approved.first(where: { $0.style?.lowercased() == "flat" }),
               let url = flat.url.flatMap(Self.sanitizedURL) {
                return url
            }
            for item in approved {
                if let url = item.url.flatMap(Self.sanitizedURL) {
                    return url
                }
            }
        }
        return nil
    }

    static func pickBestURL(from images: [FanartImage]?, preferredLanguages: [String]) -> URL? {
        pickTopURLs(from: images, preferredLanguages: preferredLanguages, limit: 1).first
    }

    static func pickBackdrops(
        backgrounds: [FanartImage]?,
        backgrounds4K: [FanartImage]?,
        thumbs: [FanartImage]?,
        preferredLanguages: [String],
        limit: Int
    ) -> [URL] {
        guard limit > 0 else { return [] }
        var result = pickTopURLs(from: backgrounds4K, preferredLanguages: preferredLanguages, limit: limit)
        var seen = Set(result)
        if result.count < limit {
            for url in pickTopURLs(from: backgrounds, preferredLanguages: preferredLanguages, limit: limit)
            where seen.insert(url).inserted {
                result.append(url)
                if result.count >= limit { break }
            }
        }
        if result.isEmpty, let thumbs, !thumbs.isEmpty {
            result = pickTopURLs(from: thumbs, preferredLanguages: preferredLanguages, limit: limit)
        }
        return result
    }

    static func pickTopURLs(
        from images: [FanartImage]?,
        preferredLanguages: [String],
        limit: Int
    ) -> [URL] {
        guard let images, !images.isEmpty, limit > 0 else { return [] }
        let normalizedLanguages = preferredLanguages.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let ranked = images.compactMap { image -> (url: URL, langRank: Int, likes: Int)? in
            guard let url = image.url.flatMap(Self.sanitizedURL) else { return nil }
            let lang = (image.lang ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let langRank = normalizedLanguages.firstIndex(of: lang) ?? normalizedLanguages.count
            let likes = Int(image.likes ?? "") ?? 0
            return (url, langRank, likes)
        }
        .sorted { lhs, rhs in
            if lhs.langRank != rhs.langRank { return lhs.langRank < rhs.langRank }
            return lhs.likes > rhs.likes
        }

        var result: [URL] = []
        var seen = Set<URL>()
        for entry in ranked where seen.insert(entry.url).inserted {
            result.append(entry.url)
            if result.count >= limit { break }
        }
        return result
    }

    private func sendGET(
        path: String,
        queryItems: [URLQueryItem],
        projectAPIKey: String?,
        personalAPIKey: String?
    ) async throws -> Data? {
        let project = projectAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let personal = personalAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasProject = project?.isEmpty == false
        let hasPersonal = personal?.isEmpty == false
        guard hasProject || hasPersonal else {
            VanmoLogger.metadata.info("[MetadataFlow][Fanart] skip path=\(path, privacy: .public) reason=noAPIKey")
            return nil
        }

        var components = URLComponents(url: Self.baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !queryItems.isEmpty {
            components?.queryItems = queryItems
        }
        guard let url = components?.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let project, !project.isEmpty {
            request.setValue(project, forHTTPHeaderField: "api-key")
        }
        if let personal, !personal.isEmpty {
            request.setValue(personal, forHTTPHeaderField: "client-key")
        }

        let sourceTag = queryItems.first(where: { $0.name == "source" })?.value ?? "none"
        var attempt = 0
        while true {
            let startedAt = CFAbsoluteTimeGetCurrent()
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await fetcher(request)
            } catch {
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
                VanmoLogger.metadata.error("[MetadataFlow][Fanart] requestFail path=\(path, privacy: .public) source=\(sourceTag, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                throw error
            }
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            guard let http = response as? HTTPURLResponse else {
                return data
            }
            if http.statusCode == 404 {
                VanmoLogger.metadata.info("[MetadataFlow][Fanart] http404 path=\(path, privacy: .public) source=\(sourceTag, privacy: .public) hasProjectKey=\(hasProject, privacy: .public) hasPersonalKey=\(hasPersonal, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
                return nil
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                VanmoLogger.metadata.error("[MetadataFlow][Fanart] authFail path=\(path, privacy: .public) status=\(http.statusCode, privacy: .public) hasProjectKey=\(hasProject, privacy: .public) hasPersonalKey=\(hasPersonal, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
                throw NetworkError.authenticationFailed
            }
            if http.statusCode == 429, attempt < Self.maxRateLimitRetries {
                attempt += 1
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init) ?? TimeInterval(1 << attempt)
                VanmoLogger.metadata.info("[MetadataFlow][Fanart] rateLimit path=\(path, privacy: .public) attempt=\(attempt, privacy: .public) retryAfter=\(retryAfter, privacy: .public)s")
                try await sleeper(min(retryAfter, 10))
                continue
            }
            guard (200...299).contains(http.statusCode) else {
                VanmoLogger.metadata.error("[MetadataFlow][Fanart] httpError path=\(path, privacy: .public) source=\(sourceTag, privacy: .public) status=\(http.statusCode, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
                throw NetworkError.transferFailed("Fanart.tv HTTP \(http.statusCode)")
            }
            VanmoLogger.metadata.info("[MetadataFlow][Fanart] httpOK path=\(path, privacy: .public) source=\(sourceTag, privacy: .public) hasProjectKey=\(hasProject, privacy: .public) hasPersonalKey=\(hasPersonal, privacy: .public) status=\(http.statusCode, privacy: .public) bytes=\(data.count, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
            return data
        }
    }

    private static func sanitizedURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return url
    }
}

struct FanartImage: Decodable {
    let id: String?
    let url: String?
    let lang: String?
    let likes: String?
}

struct FanartMovieResponse: Decodable {
    let hdmovielogo: [FanartImage]?
    let movielogo: [FanartImage]?
    let movieposter: [FanartImage]?
    let moviebackground: [FanartImage]?
    let movie4kbackground: [FanartImage]?
    let moviethumb: [FanartImage]?
}

struct FanartTVResponse: Decodable {
    let hdtvlogo: [FanartImage]?
    let clearlogo: [FanartImage]?
    let tvposter: [FanartImage]?
    let showbackground: [FanartImage]?
    let show4kbackground: [FanartImage]?
    let tvthumb: [FanartImage]?
}

struct FanartPersonResponse: Decodable {
    let url: String?
    let portraits: [FanartPersonPortrait]?
}

struct FanartPersonPortrait: Decodable {
    let style: String?
    let status: String?
    let url: String?
}
