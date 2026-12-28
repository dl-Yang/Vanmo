import Foundation

public struct MediaIdentificationResult: Sendable, Equatable {
    public let title: String
    public let showTitle: String?
    public let episodeTitle: String?
    public let year: Int?
    public let season: Int?
    public let episode: Int?
    public let mediaType: MediaType
    public let overview: String?
    public let tmdbID: Int?
    public let confidence: Double

    public var isTV: Bool { mediaType == .tvEpisode }
}

public enum MediaIdentificationPipeline {
    public static func identify(
        fileName: String,
        directoryPath: String,
        nfoByFileName: [String: ParsedNFOMetadata] = [:]
    ) -> MediaIdentificationResult? {
        if isIgnoredRelease(fileName) {
            return nil
        }

        let parsedFile = FileNameParser.parse(fileName)
        let directory = DirectorySemanticsParser.parse(directoryPath: directoryPath)
        let nfo = resolveNFO(for: fileName, nfoByFileName: nfoByFileName)

        return merge(
            fileName: fileName,
            parsedFile: parsedFile,
            directory: directory,
            nfo: nfo
        )
    }

    // MARK: - Private

    static func isIgnoredRelease(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        let ignoredTokens = ["sample", "trailer", "preview", "teaser", "deleted.scene", "featurette"]
        return ignoredTokens.contains { lower.contains($0) }
    }

    private static func resolveNFO(
        for fileName: String,
        nfoByFileName: [String: ParsedNFOMetadata]
    ) -> ParsedNFOMetadata? {
        for candidate in NFOMetadataParser.nfoFileNameCandidates(forVideoFileName: fileName) {
            if let nfo = nfoByFileName[candidate.lowercased()] {
                return nfo
            }
        }
        return nil
    }

    private static func merge(
        fileName: String,
        parsedFile: ParsedFileName,
        directory: DirectorySemantics?,
        nfo: ParsedNFOMetadata?
    ) -> MediaIdentificationResult {
        var confidence = parsedFile.confidence
        var mediaType: MediaType = parsedFile.isTV ? .tvEpisode : .movie
        var title = parsedFile.title
        var showTitle: String? = parsedFile.isTV ? parsedFile.title : nil
        var episodeTitle: String? = parsedFile.episodeTitle
        var year = parsedFile.year
        var season = parsedFile.season
        var episode = parsedFile.episode
        var overview: String?
        var tmdbID: Int?

        if let directory {
            confidence = max(confidence, directory.confidence)
            switch directory.kind {
            case .movieRoot:
                if !parsedFile.isTV {
                    mediaType = .movie
                    if let folderTitle = directory.title, !folderTitle.isEmpty {
                        title = folderTitle
                    }
                    if year == nil {
                        year = directory.year
                    }
                }
            case .tvShowRoot:
                if let folderShow = directory.showTitle, !folderShow.isEmpty {
                    showTitle = folderShow
                    if parsedFile.title.isEmpty || parsedFile.title == folderShow {
                        title = folderShow
                    }
                }
                if parsedFile.isTV || directory.season != nil {
                    mediaType = .tvEpisode
                }
            case .tvSeason:
                mediaType = .tvEpisode
                if let folderShow = directory.showTitle, !folderShow.isEmpty {
                    showTitle = folderShow
                }
                if year == nil {
                    year = directory.year
                }
                if season == nil {
                    season = directory.season
                }
            }
        }

        if let nfo {
            confidence = max(confidence, 0.85)
            switch nfo.kind {
            case .movie:
                if let nfoTitle = nfo.title, !nfoTitle.isEmpty { title = nfoTitle }
                mediaType = .movie
            case .tvShow:
                if let nfoShow = nfo.showTitle ?? nfo.title, !nfoShow.isEmpty {
                    showTitle = nfoShow
                    title = nfoShow
                }
            case .episode:
                mediaType = .tvEpisode
                if let nfoShow = nfo.showTitle, !nfoShow.isEmpty { showTitle = nfoShow }
                if let nfoEpisodeTitle = nfo.episodeTitle, !nfoEpisodeTitle.isEmpty {
                    episodeTitle = nfoEpisodeTitle
                    title = nfoEpisodeTitle
                } else if let nfoTitle = nfo.title, !nfoTitle.isEmpty {
                    title = nfoTitle
                }
            }
            if year == nil { year = nfo.year }
            if season == nil { season = nfo.season }
            if episode == nil { episode = nfo.episode }
            overview = nfo.overview
            if tmdbID == nil { tmdbID = nfo.tmdbID }
        }

        if mediaType == .tvEpisode, let showTitle, !showTitle.isEmpty, title.isEmpty {
            title = showTitle
        }

        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            title = (fileName as NSString).deletingPathExtension
        }

        return MediaIdentificationResult(
            title: title,
            showTitle: showTitle,
            episodeTitle: episodeTitle,
            year: year,
            season: season,
            episode: episode,
            mediaType: mediaType,
            overview: overview,
            tmdbID: tmdbID,
            confidence: min(confidence, 1.0)
        )
    }
}

public extension MediaIdentificationResult {
    func clusteredEpisode(showTitle: String, episode: Int, season: Int?) -> MediaIdentificationResult {
        MediaIdentificationResult(
            title: LocalizedFormat.episodeLabel(episode),
            showTitle: showTitle,
            episodeTitle: episodeTitle,
            year: year,
            season: season ?? self.season,
            episode: episode,
            mediaType: .tvEpisode,
            overview: overview,
            tmdbID: tmdbID,
            confidence: max(confidence, 0.75)
        )
    }
}

public struct DirectorySemantics: Sendable, Equatable {
    public enum Kind: Sendable {
        case movieRoot
        case tvShowRoot
        case tvSeason
    }

    public let kind: Kind
    public let title: String?
    public let showTitle: String?
    public let year: Int?
    public let season: Int?
    public let confidence: Double
}

public struct StrictTVEpisodeDirectory: Sendable, Equatable {
    public let showTitle: String
    public let year: Int?
    public let season: Int
    public let showDirectoryPath: String

    public init(showTitle: String, year: Int?, season: Int, showDirectoryPath: String) {
        self.showTitle = showTitle
        self.year = year
        self.season = season
        self.showDirectoryPath = showDirectoryPath
    }
}

public enum DirectorySemanticsParser {
    private static let movieFolderNames: Set<String> = [
        "movies", "movie", "films", "film", "电影", "影片"
    ]

    private static let tvFolderNames: Set<String> = [
        "tv", "tv shows", "tvshows", "series", "shows", "television",
        "电视剧", "剧集", "电视", "番剧", "动漫"
    ]

    private static let specialSeasonNames: Set<String> = [
        "specials", "special", "sp", "sp0", "sp00", "ova", "oad",
        "extras", "extra", "featurettes", "bonus",
        "特别篇", "特別篇", "番外", "番外篇", "特典", "花絮", "sp篇",
        "特別編", "スペシャル", "総集編", "스페셜"
    ]

    private static let chineseDigitMap: [Character: Int] = [
        "零": 0, "〇": 0,
        "一": 1, "壹": 1,
        "二": 2, "两": 2, "兩": 2, "貳": 2, "贰": 2,
        "三": 3, "參": 3, "参": 3,
        "四": 4, "肆": 4,
        "五": 5, "伍": 5,
        "六": 6, "陸": 6, "陆": 6,
        "七": 7, "柒": 7,
        "八": 8, "捌": 8,
        "九": 9, "玖": 9
    ]

    private static let titleYearRegex = try? NSRegularExpression(pattern: #"^(.*?)(?:\((\d{4})\)|（(\d{4})）)\s*$"#)
    private static let numericSeasonRegexes: [NSRegularExpression] = [
        #"^(?:season|series)[\s._-]*(\d{1,2})$"#,
        #"^s(\d{1,2})$"#,
        #"^第\s*(\d{1,2})\s*(?:季|部|期|辑|輯|シーズン)$"#,
        #"^(?:シーズン|시즌)[\s._-]*(\d{1,2})$"#,
        #"^(\d{1,2})\s*期$"#,
        #"^(\d{1,2})$"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    private static let chineseSeasonRegex = try? NSRegularExpression(
        pattern: #"^第\s*([零〇一二两兩三四五六七八九十壹貳贰參参肆伍陸陆柒捌玖]+)\s*(?:季|部|期|辑|輯)$"#
    )

    public static func isCategoryRootFolder(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return movieFolderNames.contains(lower) || tvFolderNames.contains(lower)
    }

    public static func parseTitleYear(from folder: String) -> (String, Int?) {
        let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let regex = titleYearRegex,
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let titleRange = Range(match.range(at: 1), in: trimmed) else {
            return (trimmed, nil)
        }
        let yearRange = Range(match.range(at: 2), in: trimmed) ?? Range(match.range(at: 3), in: trimmed)
        guard let yearRange,
              let year = Int(trimmed[yearRange]),
              (1880...2200).contains(year) else {
            return (trimmed, nil)
        }
        let title = String(trimmed[titleRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            return (trimmed, nil)
        }
        return (title, year)
    }

    public static func parseSeasonNumber(from folder: String) -> Int? {
        let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        if specialSeasonNames.contains(lower) {
            return 0
        }

        let range = NSRange(trimmed.startIndex..., in: trimmed)
        for regex in numericSeasonRegexes {
            if let match = regex.firstMatch(in: trimmed, range: range),
               let seasonRange = Range(match.range(at: 1), in: trimmed),
               let season = Int(trimmed[seasonRange]),
               (0...99).contains(season) {
                return season
            }
        }

        if let regex = chineseSeasonRegex,
           let match = regex.firstMatch(in: trimmed, range: range),
           let numeralRange = Range(match.range(at: 1), in: trimmed),
           let season = parseChineseNumeral(String(trimmed[numeralRange])),
           (0...99).contains(season) {
            return season
        }

        return nil
    }

    public static func parseStrictTVShowEpisode(directoryPath: String) -> StrictTVEpisodeDirectory? {
        let components = normalizedComponents(directoryPath)
        guard components.count >= 2 else { return nil }
        let seasonFolder = components[components.count - 1]
        guard let season = parseSeasonNumber(from: seasonFolder) else { return nil }
        let showFolder = components[components.count - 2]
        guard !isCategoryRootFolder(showFolder), parseSeasonNumber(from: showFolder) == nil else { return nil }
        let (showTitle, year) = parseTitleYear(from: showFolder)
        guard !showTitle.isEmpty else { return nil }
        let showDirectoryPath = MediaItemFactory.parentDirectoryPath(for: directoryPath)
        return StrictTVEpisodeDirectory(
            showTitle: showTitle,
            year: year,
            season: season,
            showDirectoryPath: showDirectoryPath
        )
    }

    public static func parse(directoryPath: String) -> DirectorySemantics? {
        let components = normalizedComponents(directoryPath)
        guard !components.isEmpty else { return nil }

        for (index, component) in components.enumerated() {
            let lower = component.lowercased()

            if movieFolderNames.contains(lower), index + 1 < components.count {
                let movieFolder = components[index + 1]
                let (title, year) = parseTitleYear(from: movieFolder)
                return DirectorySemantics(
                    kind: .movieRoot,
                    title: title,
                    showTitle: nil,
                    year: year,
                    season: nil,
                    confidence: 0.75
                )
            }

            if tvFolderNames.contains(lower), index + 1 < components.count {
                let showFolder = components[index + 1]
                if let seasonInfo = parseSeasonFolder(components, startIndex: index + 2, showTitle: showFolder) {
                    return seasonInfo
                }
                let (showTitle, year) = parseTitleYear(from: showFolder)
                return DirectorySemantics(
                    kind: .tvShowRoot,
                    title: showTitle,
                    showTitle: showTitle,
                    year: year,
                    season: nil,
                    confidence: 0.7
                )
            }
        }

        if let seasonOnly = parseSeasonFolder(components, startIndex: components.count - 1, showTitle: nil) {
            return seasonOnly
        }

        return nil
    }

    private static func normalizedComponents(_ path: String) -> [String] {
        path
            .split(separator: "/")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func parseChineseNumeral(_ text: String) -> Int? {
        let chars = Array(text)
        guard !chars.isEmpty else { return nil }
        if chars.count == 1 {
            if chars[0] == "十" { return 10 }
            return chineseDigitMap[chars[0]]
        }
        if let tenIndex = chars.firstIndex(of: "十") {
            let tens: Int
            if tenIndex == 0 {
                tens = 1
            } else if tenIndex == 1, let digit = chineseDigitMap[chars[0]] {
                tens = digit
            } else {
                return nil
            }
            if tenIndex == chars.count - 1 {
                return tens * 10
            }
            if tenIndex == chars.count - 2, let ones = chineseDigitMap[chars[chars.count - 1]] {
                return tens * 10 + ones
            }
            return nil
        }
        var value = 0
        for ch in chars {
            guard let digit = chineseDigitMap[ch] else { return nil }
            value = value * 10 + digit
        }
        return value
    }

    private static func parseSeasonFolder(
        _ components: [String],
        startIndex: Int,
        showTitle: String?
    ) -> DirectorySemantics? {
        guard startIndex >= 0, startIndex < components.count else { return nil }
        let folder = components[startIndex]
        guard let season = parseSeasonNumber(from: folder) else { return nil }

        let resolved: (String, Int?)?
        if let showTitle {
            resolved = parseTitleYear(from: showTitle)
        } else if startIndex > 0, !isCategoryRootFolder(components[startIndex - 1]) {
            resolved = parseTitleYear(from: components[startIndex - 1])
        } else {
            resolved = nil
        }
        return DirectorySemantics(
            kind: .tvSeason,
            title: resolved?.0,
            showTitle: resolved?.0,
            year: resolved?.1,
            season: season,
            confidence: 0.8
        )
    }
}
