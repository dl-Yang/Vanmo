import Foundation

public final class EmbyService: MediaServerService, MediaSearchProviding {
    public let type: ConnectionType
    public private(set) var isConnected = false

    private var config: ConnectionConfig?
    private var accessToken: String?
    private var userId: String?
    private let session: URLSession

    /// API 路径前缀。Emby 默认 `"emby/"`，Jellyfin 默认 `""`（无前缀）。
    /// 必须以 `/` 结尾或为空，便于与后续路径段直接拼接。
    private let apiPrefix: String

    private static let clientName = "Vanmo"
    private static let clientVersion = "1.0.0"
    /// 与现有设备标识访问保持一致；跨平台通过 PlatformDeviceInfo 提供。
    private static var deviceName: String {
        let model = PlatformDeviceInfo.model
        return model.isEmpty ? "Vanmo" : model
    }

    public init(
        type: ConnectionType = .emby,
        apiPrefix: String = "emby/",
        session: URLSession = .shared
    ) {
        self.type = type
        self.apiPrefix = apiPrefix
        self.session = session
    }

    // MARK: - RemoteFileService

    public func connect(config: ConnectionConfig) async throws {
        self.config = config

        guard let username = config.username, !username.isEmpty else {
            throw NetworkError.authenticationFailed
        }

        let base = baseURL(for: config)
        let url = base.appendingPathComponent("\(apiPrefix)Users/AuthenticateByName")

        VanmoLogger.network.info("[\(self.type.displayName)] Authenticating to \(base.absoluteString) as \(username)")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(authorizationHeader, forHTTPHeaderField: "X-Emby-Authorization")

        let body: [String: String] = [
            "Username": username,
            "Pw": config.password ?? "",
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            VanmoLogger.network.error("[\(self.type.displayName)] Connection failed: \(error.localizedDescription)")
            throw NetworkError.connectionFailed(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.connectionFailed("Invalid response")
        }

        VanmoLogger.network.info("[\(self.type.displayName)] Auth response status: \(httpResponse.statusCode)")

        guard (200...299).contains(httpResponse.statusCode) else {
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                throw NetworkError.authenticationFailed
            }
            throw NetworkError.connectionFailed("HTTP \(httpResponse.statusCode)")
        }

        let authResult = try JSONDecoder().decode(EmbyAuthResponse.self, from: data)
        self.accessToken = authResult.accessToken
        self.userId = authResult.user.id
        self.isConnected = true

        EmbyCredentialStore.save(
            baseURL: base.absoluteString,
            token: authResult.accessToken,
            apiPrefix: apiPrefix,
            userId: authResult.user.id
        )

        VanmoLogger.network.info("[\(self.type.displayName)] Authenticated as \(authResult.user.name), userId=\(authResult.user.id)")
    }

    public func disconnect() async {
        isConnected = false
        accessToken = nil
        userId = nil
        config = nil
    }

    /// 复用已持久化的会话信息，避免每次都重新 AuthenticateByName。
    /// 调用方应在后续执行 `validateSession()`，无效时回退到完整认证流程。
    public func restoreSession(config: ConnectionConfig, token: String, userId: String) {
        self.config = config
        self.accessToken = token
        self.userId = userId
        self.isConnected = true
    }

    public func makeSessionContext() throws -> EmbySessionContext {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }
        return EmbySessionContext(
            type: type,
            baseURL: baseURL(for: config),
            apiPrefix: apiPrefix,
            token: token,
            userId: userId
        )
    }

    /// 校验当前 access token 是否仍然有效。
    public func validateSession() async throws {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "api_key", value: token)]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        addAuth(to: &request)

        let (data, response) = try await session.data(for: request)
        try validateEmbyResponse(response, body: data, context: "validate stored session")
    }

    public func listDirectory(path: String) async throws -> [RemoteFile] {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)

        let url: URL
        if path == "/" {
            var components = URLComponents(url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/Views"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "api_key", value: token)]
            url = components.url!
        } else {
            var components = URLComponents(url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/Items"), resolvingAgainstBaseURL: false)!
            components.queryItems = [
                URLQueryItem(name: "ParentId", value: path),
                URLQueryItem(name: "Fields", value: "Path,Size,DateCreated,MediaSources"),
                URLQueryItem(name: "EnableUserData", value: "true"),
                URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop"),
                URLQueryItem(name: "ImageTypeLimit", value: "1"),
                URLQueryItem(name: "api_key", value: token),
            ]
            url = components.url!
        }

        VanmoLogger.network.info("[\(self.type.displayName)] Listing: \(url.safePlaybackLogDescription)")

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        addAuth(to: &request)

        let (data, response) = try await session.data(for: request)

        try validateEmbyResponse(response, body: data, context: "list items")

        let files = try Self.remoteFiles(fromListing: data, baseURL: base, apiPrefix: apiPrefix, token: token)
        VanmoLogger.network.info("[\(self.type.displayName)] Found \(files.count) items")
        return files
    }

    /// 把 `Users/{id}/Items` 响应映射成 Files 浏览条目，附带海报 / 背景图与服务器观看进度。
    static func remoteFiles(fromListing data: Data, baseURL: URL, apiPrefix: String, token: String) throws -> [RemoteFile] {
        let result = try JSONDecoder().decode(EmbyItemsResponse.self, from: data)
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        func imageURL(itemId: String, type: String) -> URL? {
            URL(string: "\(base)/\(apiPrefix)Items/\(itemId)/Images/\(type)?maxWidth=640&quality=85&api_key=\(token)")
        }

        return result.items.map { item in
            let isFolder = item.isFolder ?? (item.type == "Folder" || item.type == "CollectionFolder" || item.type == "UserView")
            let fileType = Self.remoteFileType(itemType: item.type, isFolder: isFolder, path: item.path, name: item.name)

            let posterURL: URL? = if item.imageTags?.primary != nil {
                imageURL(itemId: item.id, type: "Primary")
            } else if item.seriesPrimaryImageTag != nil, let seriesId = item.seriesId {
                imageURL(itemId: seriesId, type: "Primary")
            } else {
                nil
            }
            let backdropURL: URL? = if item.backdropImageTags?.isEmpty == false {
                imageURL(itemId: item.id, type: "Backdrop/0")
            } else if item.parentBackdropImageTags?.isEmpty == false, let parentId = item.parentBackdropItemId {
                imageURL(itemId: parentId, type: "Backdrop/0")
            } else {
                nil
            }

            return RemoteFile(
                name: item.name,
                path: item.id,
                size: item.size ?? 0,
                isDirectory: isFolder,
                modifiedDate: nil,
                type: fileType,
                posterURL: posterURL,
                backdropURL: backdropURL,
                playbackPosition: item.userData?.playbackPositionTicks.map { TimeInterval($0) / 10_000_000 },
                runtime: item.runTimeTicks.map { TimeInterval($0) / 10_000_000 },
                isPlayed: item.userData?.played ?? false
            )
        }
    }

    /// Emby `Name` 是片名而非文件名，不能单靠扩展名判断是否可播放。
    static func remoteFileType(itemType: String, isFolder: Bool, path: String?, name: String) -> RemoteFileType {
        if isFolder { return .directory }
        if ["Movie", "Episode", "Video", "MusicVideo", "Trailer"].contains(itemType) { return .video }
        if let path, !path.isEmpty { return RemoteFileType.from(filename: path) }
        return RemoteFileType.from(filename: name)
    }

    public func streamURL(for file: RemoteFile) async throws -> URL {
        guard let config, let token = accessToken else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        let ext = (file.name as NSString).pathExtension.lowercased()
        let streamPath = ext.isEmpty
            ? "\(apiPrefix)Videos/\(file.path)/stream"
            : "\(apiPrefix)Videos/\(file.path)/stream.\(ext)"
        var components = URLComponents(
            url: base.appendingPathComponent(streamPath),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "static", value: "true"),
            URLQueryItem(name: "api_key", value: token),
        ]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }
        return url
    }

    public func download(
        file: RemoteFile,
        to localURL: URL,
        progress: @escaping (Double) -> Void
    ) async throws {
        guard isConnected, let config, let token = accessToken else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Items/\(file.path)/Download"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "api_key", value: token)]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        addAuth(to: &request)

        let (tempURL, response) = try await session.download(for: request)

        if let httpResponse = response as? HTTPURLResponse {
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                try? FileManager.default.removeItem(at: tempURL)
                throw NetworkError.authenticationFailed
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                try? FileManager.default.removeItem(at: tempURL)
                throw NetworkError.connectionFailed("download HTTP \(httpResponse.statusCode)")
            }
        }
        try FileManager.default.moveItem(at: tempURL, to: localURL)
        progress(1.0)
    }

    // MARK: - MediaServerService

    public func streamMediaItems(
        since: Date?,
        pageSize: Int
    ) -> AsyncThrowingStream<[ServerMediaItem], Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await fetchPages(since: since, pageSize: pageSize, yield: { page in
                        continuation.yield(page)
                    })
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func fetchPages(
        since: Date?,
        pageSize: Int,
        yield: ([ServerMediaItem]) -> Void
    ) async throws {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)

        var startIndex = 0
        var page = 0
        while true {
            try Task.checkCancellation()

            var components = URLComponents(
                url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/Items"),
                resolvingAgainstBaseURL: false
            )!
            var queryItems: [URLQueryItem] = [
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "Fields", value: "Overview,Genres,People,ProductionYear,ProviderIds,OriginalTitle,RunTimeTicks,MediaSources,MediaStreams,OfficialRating,ProductionLocations,DateLastSaved,SeriesName,SeriesId,ParentIndexNumber,IndexNumber,UserData"),
                URLQueryItem(name: "SortBy", value: "SortName"),
                URLQueryItem(name: "SortOrder", value: "Ascending"),
                URLQueryItem(name: "StartIndex", value: String(startIndex)),
                URLQueryItem(name: "Limit", value: String(pageSize)),
                URLQueryItem(name: "api_key", value: token),
            ]
            if let since {
                queryItems.append(URLQueryItem(name: "MinDateLastSaved", value: Self.embyDateFormatter.string(from: since)))
            }
            components.queryItems = queryItems

            guard let url = components.url else {
                throw NetworkError.invalidURL
            }

            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            addAuth(to: &request)

            let (data, response) = try await session.data(for: request)
            try validateEmbyResponse(response, body: data, context: "fetch media items")

            let result = try JSONDecoder().decode(EmbyMediaResponse.self, from: data)
            let mapped = result.items.compactMap { item in
                mapEmbyMediaItem(item, baseURL: base, token: token)
            }

            VanmoLogger.network.info("[\(self.type.displayName)] page=\(page) start=\(startIndex) fetched=\(result.items.count) total=\(result.totalRecordCount)")

            if !mapped.isEmpty {
                yield(mapped)
            }

            startIndex += result.items.count
            page += 1

            if result.items.isEmpty || startIndex >= result.totalRecordCount {
                break
            }
        }
    }

    private static let embyDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private func mapEmbyMediaItem(_ item: EmbyMediaDetail, baseURL: URL, token: String) -> ServerMediaItem? {
        EmbyItemMapper.map(item, baseURL: baseURL, apiPrefix: apiPrefix, token: token)
    }

    /// 从 Emby 返回的 Path 中提取文件名，兼容 Unix (`/`) 与 Windows (`\`) 分隔符。
    public static func extractFileName(from path: String) -> String? {
        let separators = CharacterSet(charactersIn: "/\\")
        let parts = path.components(separatedBy: separators)
        return parts.last(where: { !$0.isEmpty })
    }

    // MARK: - Private

    private func baseURL(for config: ConnectionConfig) -> URL {
        let host = config.host.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))

        if host.hasPrefix("http://") || host.hasPrefix("https://") {
            return URL(string: host)!
        }

        let scheme = config.port == 443 ? "https" : "http"
        let portSuffix = (config.port == 80 || config.port == 443) ? "" : ":\(config.port)"
        return URL(string: "\(scheme)://\(host)\(portSuffix)")!
    }

    private var authorizationHeader: String {
        let deviceId = PlatformDeviceInfo.deviceIdentifier
        return "MediaBrowser Client=\"\(Self.clientName)\", Device=\"\(Self.deviceName)\", DeviceId=\"\(deviceId)\", Version=\"\(Self.clientVersion)\""
    }

    private func addAuth(to request: inout URLRequest) {
        if let token = accessToken {
            request.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        }
    }

    // MARK: - Live Library API

    private static let liveItemFields =
        "Overview,Genres,People,ProductionYear,ProviderIds,OriginalTitle,RunTimeTicks,MediaSources,MediaStreams,OfficialRating,ProductionLocations,DateCreated,SeriesName,SeriesId,ParentIndexNumber,IndexNumber,UserData"

    private static func includeItemTypes(for collectionType: EmbyCollectionType) -> String {
        switch collectionType {
        case .movies:
            return "Movie"
        case .tvshows:
            return "Series"
        case .playlists:
            return "Movie,Series,Video"
        }
    }

    /// 拉取当前用户可见的媒体库根目录，仅保留 movies / tvshows / playlists。
    public func fetchVirtualFolders(
        connectionId: UUID,
        connectionName: String
    ) async throws -> [CollectionFolder] {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/Views"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "api_key", value: token)]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        addAuth(to: &request)

        let (data, response) = try await session.data(for: request)

        try validateEmbyResponse(response, body: data, context: "fetch user views")

        let result = try Self.makeJSONDecoder().decode(EmbyItemsResponse.self, from: data)
        let baseStr = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefix = apiPrefix.isEmpty ? "" : apiPrefix

        return result.items.compactMap { item in
            guard let collectionType = EmbyCollectionType(raw: item.collectionType) else {
                return nil
            }

            let posterURL = URL(
                string: "\(baseStr)/\(prefix)Items/\(item.id)/Images/Primary?maxHeight=600&quality=90&api_key=\(token)"
            )

            return CollectionFolder(
                id: item.id,
                name: item.name,
                collectionType: collectionType,
                posterURL: posterURL,
                serverConnectionId: connectionId,
                serverConnectionName: connectionName
            )
        }
    }

    /// CollectionFolder 二级列表。
    public func fetchCollectionFolderItems(
        parentId: String,
        collectionType: EmbyCollectionType,
        startIndex: Int = 0,
        pageSize: Int = 50,
        sortBy: String = "SortName",
        sortOrder: String = "Ascending"
    ) async throws -> ServerItemsPage {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/Items"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "ParentId", value: parentId),
            URLQueryItem(name: "IncludeItemTypes", value: Self.includeItemTypes(for: collectionType)),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "Fields", value: Self.liveItemFields),
            URLQueryItem(name: "SortBy", value: sortBy),
            URLQueryItem(name: "SortOrder", value: sortOrder),
            URLQueryItem(name: "StartIndex", value: String(startIndex)),
            URLQueryItem(name: "Limit", value: String(pageSize)),
            URLQueryItem(name: "api_key", value: token),
        ]

        return try await fetchItemsPage(components: components, baseURL: base, token: token, context: "fetch collection folder items")
    }

    /// 继续观看。
    public func fetchResumeItems(limit: Int = 20) async throws -> [ServerMediaItem] {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/Items/Resume"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            // Emby Resume 端点默认不递归且类型范围窄，需显式带上
            // Recursive + MediaTypes=Video 才能拿到全部正在观看的视频。
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "MediaTypes", value: "Video"),
            URLQueryItem(name: "Limit", value: String(limit)),
            URLQueryItem(name: "Fields", value: Self.liveItemFields),
            URLQueryItem(name: "api_key", value: token),
        ]

        let page = try await fetchItemsPage(components: components, baseURL: base, token: token, context: "fetch resume items")
        return page.items
    }

    /// 最近添加。
    public func fetchLatestItems(limit: Int = 20) async throws -> [ServerMediaItem] {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/Items/Latest"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "Limit", value: String(limit)),
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series"),
            URLQueryItem(name: "Fields", value: Self.liveItemFields),
            URLQueryItem(name: "api_key", value: token),
        ]

        let page = try await fetchItemsPage(components: components, baseURL: base, token: token, context: "fetch latest items")
        return page.items
    }

    /// 收藏。
    public func fetchFavoriteItems() async throws -> [ServerMediaItem] {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/Items"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "Filters", value: "IsFavorite"),
            URLQueryItem(name: "Recursive", value: "true"),
            // 收藏可以是 Movie / Series / Episode / 通用 Video，统一放宽。
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series,Episode,Video"),
            URLQueryItem(name: "Fields", value: Self.liveItemFields),
            URLQueryItem(name: "SortBy", value: "SortName"),
            URLQueryItem(name: "SortOrder", value: "Ascending"),
            URLQueryItem(name: "api_key", value: token),
        ]

        let page = try await fetchItemsPage(components: components, baseURL: base, token: token, context: "fetch favorite items")
        return page.items
    }

    /// 服务端全局搜索，覆盖 Emby/Jellyfin 当前用户可见的视频库。
    public func searchMedia(query: String, limit: Int = 30) async throws -> [ServerMediaItem] {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/Items"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "SearchTerm", value: trimmed),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series,Episode,Video"),
            URLQueryItem(name: "Fields", value: Self.liveItemFields),
            URLQueryItem(name: "SortBy", value: "SortName"),
            URLQueryItem(name: "SortOrder", value: "Ascending"),
            URLQueryItem(name: "Limit", value: String(limit)),
            URLQueryItem(name: "api_key", value: token),
        ]

        let page = try await fetchItemsPage(components: components, baseURL: base, token: token, context: "search media")
        return page.items
    }

    /// 设置条目的收藏状态。
    public func setFavorite(itemId: String, isFavorite: Bool) async throws {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/FavoriteItems/\(itemId)"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "api_key", value: token)]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = isFavorite ? "POST" : "DELETE"
        request.timeoutInterval = 15
        addAuth(to: &request)

        let (data, response) = try await session.data(for: request)
        try validateEmbyResponse(response, body: data, context: "set favorite")
    }

    /// 上报播放开始（Playback Check-in）。
    public func reportPlaybackStarted(
        itemId: String,
        mediaSourceId: String? = nil,
        positionTicks: Int64,
        playSessionId: String,
        isTranscoding: Bool = false
    ) async throws {
        try await postPlaybackCheckIn(
            path: "\(apiPrefix)Sessions/Playing",
            body: playbackCheckInBody(
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                positionTicks: positionTicks,
                playSessionId: playSessionId,
                isTranscoding: isTranscoding,
                isPaused: false,
                eventName: nil
            ),
            context: "report playback started"
        )
    }

    /// 上报播放进度；转码会话的进度同时为服务端转码任务续期。
    public func reportPlaybackProgress(
        itemId: String,
        mediaSourceId: String? = nil,
        positionTicks: Int64,
        isPaused: Bool,
        eventName: String,
        playSessionId: String,
        isTranscoding: Bool = false
    ) async throws {
        try await postPlaybackCheckIn(
            path: "\(apiPrefix)Sessions/Playing/Progress",
            body: playbackCheckInBody(
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                positionTicks: positionTicks,
                playSessionId: playSessionId,
                isTranscoding: isTranscoding,
                isPaused: isPaused,
                eventName: eventName
            ),
            context: "report playback progress"
        )
    }

    /// 上报播放结束；服务端按 DeviceId + PlaySessionId 结束对应的转码任务。
    public func reportPlaybackStopped(
        itemId: String,
        mediaSourceId: String? = nil,
        positionTicks: Int64,
        playSessionId: String,
        isTranscoding: Bool = false
    ) async throws {
        try await postPlaybackCheckIn(
            path: "\(apiPrefix)Sessions/Playing/Stopped",
            body: playbackCheckInBody(
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                positionTicks: positionTicks,
                playSessionId: playSessionId,
                isTranscoding: isTranscoding,
                isPaused: false,
                eventName: nil
            ),
            context: "report playback stopped"
        )
    }

    /// 结束本设备某个 PlaySessionId 下仍在运行的转码任务（换清晰度时丢弃的旧转码）。
    public func stopActiveEncodings(playSessionId: String) async throws {
        guard isConnected, let config, let token = accessToken else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Videos/ActiveEncodings"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "DeviceId", value: PlatformDeviceInfo.deviceIdentifier),
            URLQueryItem(name: "PlaySessionId", value: playSessionId),
            URLQueryItem(name: "api_key", value: token),
        ]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 15
        addAuth(to: &request)

        let (data, response) = try await session.data(for: request)
        try validateEmbyResponse(response, body: data, context: "stop active encodings")
    }

    /// 标记条目已看 / 未看。
    public func setPlayed(itemId: String, isPlayed: Bool) async throws {
        guard isConnected, let config, let token = accessToken, let userId else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent("\(apiPrefix)Users/\(userId)/PlayedItems/\(itemId)"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "api_key", value: token)]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = isPlayed ? "POST" : "DELETE"
        request.timeoutInterval = 15
        addAuth(to: &request)

        let (data, response) = try await session.data(for: request)
        try validateEmbyResponse(response, body: data, context: "set played")
    }

    /// 秒 → Emby ticks（1s = 10_000_000 ticks）。
    public static func positionTicks(fromSeconds seconds: TimeInterval) -> Int64 {
        Int64((max(0, seconds) * 10_000_000.0).rounded())
    }

    private func playbackCheckInBody(
        itemId: String,
        mediaSourceId: String?,
        positionTicks: Int64,
        playSessionId: String,
        isTranscoding: Bool,
        isPaused: Bool,
        eventName: String?
    ) -> [String: Any] {
        var body: [String: Any] = [
            "ItemId": itemId,
            "MediaSourceId": mediaSourceId ?? itemId,
            "PositionTicks": positionTicks,
            "PlaySessionId": playSessionId,
            "CanSeek": true,
            "PlayMethod": isTranscoding ? "Transcode" : "DirectPlay",
            "IsPaused": isPaused,
        ]
        if let eventName {
            body["EventName"] = eventName
        }
        return body
    }

    private func postPlaybackCheckIn(
        path: String,
        body: [String: Any],
        context: String
    ) async throws {
        guard isConnected, let config, let token = accessToken else {
            throw NetworkError.notConnected
        }

        let base = baseURL(for: config)
        var components = URLComponents(
            url: base.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "api_key", value: token)]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        addAuth(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        try validateEmbyResponse(response, body: data, context: context)
    }

    private func fetchItemsPage(
        components: URLComponents,
        baseURL: URL,
        token: String,
        context: String
    ) async throws -> ServerItemsPage {
        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        addAuth(to: &request)

        let (data, response) = try await session.data(for: request)

        try validateEmbyResponse(response, body: data, context: context)

        let page = try Self.decodeServerItemsPage(from: data, baseURL: baseURL, apiPrefix: apiPrefix, token: token)
        return page
    }

    static func decodeServerItemsPage(
        from data: Data,
        baseURL: URL,
        apiPrefix: String,
        token: String
    ) throws -> ServerItemsPage {
        // 不同 Emby 端点的响应 shape 不一致：
        //  - `/Users/{id}/Items`、`/Users/{id}/Items/Resume` 返回 `{Items, TotalRecordCount}` 包装。
        //  - `/Users/{id}/Items/Latest` 直接返回 `[BaseItemDto, ...]` 顶层数组。
        // 这里同时兼容两种格式，保持上层 ServerItemsPage 不变。
        let topLevelIsArray: Bool = {
            guard let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                return false
            }
            return obj is [Any]
        }()

        let detailItems: [EmbyMediaDetail]
        let totalCount: Int
        if topLevelIsArray {
            detailItems = try Self.makeJSONDecoder().decode([EmbyMediaDetail].self, from: data)
            totalCount = detailItems.count
        } else {
            let result = try Self.makeJSONDecoder().decode(EmbyMediaResponse.self, from: data)
            detailItems = result.items
            totalCount = result.totalRecordCount
        }

        let mapped = detailItems.compactMap { item in
            EmbyItemMapper.map(item, baseURL: baseURL, apiPrefix: apiPrefix, token: token)
        }

        return ServerItemsPage(items: mapped, totalRecordCount: totalCount)
    }

    fileprivate static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            // Emby 常见输出 `2026-05-23T12:10:31.0000000Z`（7 位 fractional），
            // ISO8601DateFormatter 只支持 3 位，先把多余位截掉再解析。
            let normalized = string.replacingOccurrences(
                of: #"\.(\d{3})\d+"#,
                with: ".$1",
                options: .regularExpression
            )
            if let date = iso8601WithFractional.date(from: normalized) ?? iso8601Basic.date(from: normalized) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date: \(string)")
        }
        return decoder
    }

    private static let iso8601WithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let iso8601Basic: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

}

public struct EmbySessionContext: Sendable {
    public let type: ConnectionType
    public let baseURL: URL
    public let apiPrefix: String
    public let token: String
    public let userId: String
}

// MARK: - Item Mapping

fileprivate enum EmbyItemMapper {
    public static func map(
        _ item: EmbyMediaDetail,
        baseURL: URL,
        apiPrefix: String,
        token: String
    ) -> ServerMediaItem? {
        let mediaType = MediaType.from(embyType: item.type)
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefix = apiPrefix.isEmpty ? "" : apiPrefix

        let posterURL: URL? = if item.imageTags?.primary != nil {
            URL(string: "\(base)/\(prefix)Items/\(item.id)/Images/Primary?maxHeight=600&quality=90&api_key=\(token)")
        } else {
            nil
        }

        let seriesPosterURL: URL? = if mediaType == .tvEpisode,
            let seriesId = item.seriesId,
            !seriesId.isEmpty,
            item.seriesPrimaryImageTag != nil {
            URL(string: "\(base)/\(prefix)Items/\(seriesId)/Images/Primary?maxHeight=600&quality=90&api_key=\(token)")
        } else {
            nil
        }

        let backdropURLs: [URL] = if let backdrops = item.backdropImageTags, !backdrops.isEmpty {
            backdrops.enumerated().compactMap { index, tag in
                URL(string: "\(base)/\(prefix)Items/\(item.id)/Images/Backdrop/\(index)?tag=\(tag)&maxWidth=1920&quality=80&api_key=\(token)")
            }
        } else if let parentBackdrops = item.parentBackdropImageTags,
                  !parentBackdrops.isEmpty,
                  let parentId = (item.parentBackdropItemId?.isEmpty == false ? item.parentBackdropItemId : nil) ?? item.seriesId,
                  !parentId.isEmpty {
            parentBackdrops.enumerated().compactMap { index, tag in
                URL(string: "\(base)/\(prefix)Items/\(parentId)/Images/Backdrop/\(index)?tag=\(tag)&maxWidth=1920&quality=80&api_key=\(token)")
            }
        } else {
            []
        }
        let backdropURL: URL? = backdropURLs.first

        let parentLogoTarget = (item.parentLogoItemId?.isEmpty == false ? item.parentLogoItemId : nil) ?? item.seriesId
        let logoURL: URL? = if item.imageTags?.logo != nil {
            URL(string: "\(base)/\(prefix)Items/\(item.id)/Images/Logo?maxHeight=300&quality=90&api_key=\(token)")
        } else if let parentLogoTag = item.parentLogoImageTag,
                  !parentLogoTag.isEmpty,
                  let logoItemId = parentLogoTarget,
                  !logoItemId.isEmpty {
            URL(string: "\(base)/\(prefix)Items/\(logoItemId)/Images/Logo?tag=\(parentLogoTag)&maxHeight=300&quality=90&api_key=\(token)")
        } else {
            nil
        }

        let streamURL: URL
        if mediaType == .tvShow {
            streamURL = URL(string: "vanmo://series/\(item.id)")!
        } else if mediaType.isBrowsable {
            streamURL = URL(string: "vanmo://emby-container/\(item.id)")!
        } else if mediaType == .audio {
            streamURL = URL(string: "\(base)/\(prefix)Audio/\(item.id)/stream?api_key=\(token)")!
        } else if mediaType == .photo {
            streamURL = URL(string: "\(base)/\(prefix)Items/\(item.id)/Images/Primary?api_key=\(token)")!
        } else if mediaType == .movie || mediaType == .tvEpisode || mediaType == .other {
            streamURL = URL(string: "\(base)/\(prefix)Videos/\(item.id)/stream?static=true&api_key=\(token)")!
        } else {
            streamURL = URL(string: "vanmo://emby-item/\(item.id)")!
        }

        let director = item.people?.first(where: { $0.type == "Director" })?.name
        let actorPeople = Array(item.people?.filter { $0.type == "Actor" }.prefix(10) ?? [])
        let castMembers: [CastMemberInfo] = actorPeople.map { person in
            let profileURL = embyPersonImageURL(
                person: person,
                base: base,
                prefix: prefix,
                token: token
            )
            let roleName = person.role?.trimmingCharacters(in: .whitespacesAndNewlines)
            return CastMemberInfo(
                id: person.id ?? person.name,
                name: person.name,
                role: (roleName?.isEmpty == false) ? roleName : nil,
                profileRemoteURL: profileURL
            )
        }
        let cast = castMembers.map(\.name)

        let durationSeconds: TimeInterval = if let ticks = item.runTimeTicks {
            Double(ticks) / 10_000_000.0
        } else {
            0
        }

        let tmdbID: Int? = if let tmdbStr = item.providerIds?["Tmdb"] {
            Int(tmdbStr)
        } else {
            nil
        }

        let primarySource = item.mediaSources?.first
        let originalFileName = primarySource?.path.flatMap(EmbyService.extractFileName(from:))
        let container = primarySource?.container.flatMap { $0.isEmpty ? nil : $0 }
        let fileSize = primarySource?.size ?? 0
        let videoSize = videoDimensions(from: primarySource)
        let videoStream = primaryVideoStream(from: primarySource)
        let videoCodec = MediaCapabilityTags.normalizedVideoCodec(videoStream?.codec)
        let videoBitDepth = resolvedBitDepth(from: videoStream)
        let bitRate = primarySource?.bitrate ?? videoStream?.bitRate
        let dynamicRange = resolvedDynamicRange(from: primarySource)
        let audioTracks = mappedAudioTracks(from: primarySource)

        let showTitle = item.seriesName
        let seasonNumber = item.parentIndexNumber
        let episodeNumber = item.indexNumber
        let episodeTitle = mediaType == .tvEpisode ? item.name : nil

        let lastPlaybackPosition: TimeInterval = if let ticks = item.userData?.playbackPositionTicks {
            Double(ticks) / 10_000_000.0
        } else {
            0
        }

        // Emby Resume API 返回的项一定有 PlaybackPositionTicks，但 LastPlayedDate
        // 在某些版本/配置下可能缺失。为了让"继续观看"能识别，这种情况用
        // dateCreated 作 fallback，保留 nil 行为仅限于完全没看过的项。
        let resolvedLastPlayedAt: Date? = {
            if let date = item.userData?.lastPlayedDate {
                return date
            }
            if lastPlaybackPosition > 0 {
                return item.dateCreated ?? Date()
            }
            return nil
        }()

        return ServerMediaItem(
            serverId: item.id,
            title: item.name,
            originalTitle: item.originalTitle,
            year: item.productionYear,
            overview: item.overview,
            rating: item.communityRating,
            contentRating: item.officialRating,
            mediaType: mediaType,
            posterURL: posterURL,
            seriesPosterURL: seriesPosterURL,
            backdropURL: backdropURL,
            backdropURLs: backdropURLs,
            logoURL: logoURL,
            genres: item.genres ?? [],
            director: director,
            cast: cast,
            castMembers: castMembers,
            originCountry: item.productionLocations ?? [],
            tmdbID: tmdbID,
            streamURL: streamURL,
            fileSize: fileSize,
            duration: durationSeconds,
            originalFileName: originalFileName,
            container: container,
            videoWidth: videoSize.width,
            videoHeight: videoSize.height,
            videoCodec: videoCodec,
            videoBitDepth: videoBitDepth,
            bitRate: bitRate,
            dynamicRange: dynamicRange,
            audioTracks: audioTracks,
            showTitle: showTitle,
            seasonNumber: seasonNumber,
            episodeNumber: episodeNumber,
            episodeTitle: episodeTitle,
            seriesId: item.seriesId,
            dateCreated: item.dateCreated,
            lastPlayedAt: resolvedLastPlayedAt,
            lastPlaybackPosition: lastPlaybackPosition,
            isFavoriteOnServer: item.userData?.isFavorite ?? false,
            isWatchedOnServer: item.userData?.played ?? false
        )
    }

    fileprivate static func videoDimensions(from source: EmbyMediaSource?) -> (width: Int?, height: Int?) {
        if let width = source?.width, width > 0, let height = source?.height, height > 0 {
            return (width, height)
        }
        if let video = source?.mediaStreams?.first(where: { $0.type?.caseInsensitiveCompare("Video") == .orderedSame }) {
            return (video.width, video.height)
        }
        return (source?.width, source?.height)
    }

    fileprivate static func primaryVideoStream(from source: EmbyMediaSource?) -> EmbyMediaStream? {
        source?.mediaStreams?.first(where: { $0.type?.caseInsensitiveCompare("Video") == .orderedSame })
    }

    fileprivate static func resolvedBitDepth(from stream: EmbyMediaStream?) -> Int? {
        if let bitDepth = stream?.bitDepth, bitDepth > 0 {
            return bitDepth
        }
        if let profile = stream?.profile?.lowercased(), profile.contains("10") {
            return 10
        }
        return nil
    }

    fileprivate static func resolvedDynamicRange(from source: EmbyMediaSource?) -> String? {
        let streams = source?.mediaStreams ?? []
        if let videoStream = streams.first(where: { $0.type?.caseInsensitiveCompare("Video") == .orderedSame }) {
            if let detected = MediaCapabilityTags.detectDynamicRangeValue(
                videoRange: videoStream.videoRange,
                videoRangeType: videoStream.videoRangeType,
                colorTransfer: videoStream.colorTransfer
            ), detected != .sdr {
                return detected.rawValue
            }
        }
        if streams.contains(where: { stream in
            MediaCapabilityTags.isDolbyVisionRange(stream.videoRange)
                || MediaCapabilityTags.isDolbyVisionRange(stream.videoRangeType)
        }) {
            return DynamicRange.dolbyVision.rawValue
        }
        return nil
    }

    fileprivate static func mappedAudioTracks(from source: EmbyMediaSource?) -> [AudioTrackInfo] {
        let streams = source?.mediaStreams ?? []
        return streams
            .filter { $0.type?.caseInsensitiveCompare("Audio") == .orderedSame }
            .enumerated()
            .map { index, stream in
                AudioTrackInfo(
                    id: index,
                    language: stream.language,
                    title: stream.displayTitle ?? stream.title,
                    codec: stream.codec,
                    channels: stream.channels
                )
            }
    }

    fileprivate static func dolbyDynamicRange(from source: EmbyMediaSource?) -> String? {
        let streams = source?.mediaStreams ?? []
        if streams.contains(where: { stream in
            MediaCapabilityTags.isDolbyVisionRange(stream.videoRange)
        }) {
            return DynamicRange.dolbyVision.rawValue
        }
        return nil
    }

    private static func embyPersonImageURL(
        person: EmbyPerson,
        base: String,
        prefix: String,
        token: String
    ) -> URL? {
        guard let personId = person.id else { return nil }

        var components = URLComponents(
            string: "\(base)/\(prefix)Items/\(personId)/Images/Primary"
        )!
        var queryItems = [
            URLQueryItem(name: "maxHeight", value: "300"),
            URLQueryItem(name: "quality", value: "90"),
            URLQueryItem(name: "api_key", value: token),
        ]
        if let tag = person.primaryImageTag {
            queryItems.append(URLQueryItem(name: "tag", value: tag))
        }
        components.queryItems = queryItems
        return components.url
    }
}

// MARK: - Debug Logging Helpers

/// Emby / Jellyfin 网络请求的调试日志工具。
///
/// 仅在 DEBUG 构建中使用，目的是让真机 / 模拟器调试时能在 Xcode Console
/// 看到「请求 URL + 状态码 + 响应体」。所有输出会做两件事：
///
/// 1. 把 URL 里的 `api_key` / `X-Emby-Token` / `AccessToken` 等查询参数脱敏成
///    `=***`，避免在控制台粘贴时把 access token 顺手贴出去。
/// 2. 把响应 JSON 里的 `AccessToken`、`Password`、`Pw` 等字段递归脱敏；非 JSON
///    或解析失败时降级为原始字符串预览。
///
/// 响应体最长截断到 `maxLength` 字符（默认 4000），避免单条日志把 Console
/// 撑爆——扫库分页的响应单页可达数百 KB。
fileprivate enum EmbyDebugLog {
    /// JSON 中需要脱敏的字段名（大小写不敏感）。
    private static let sensitiveJSONKeys: Set<String> = [
        "accesstoken",
        "access_token",
        "token",
        "password",
        "pw",
        "x-emby-token",
        "api_key",
        "apikey",
    ]

    /// URL 查询参数中需要脱敏的 key（大小写不敏感）。
    private static let sensitiveURLKeys: [String] = [
        "api_key",
        "ApiKey",
        "AccessToken",
        "X-Emby-Token",
        "X-MediaBrowser-Token",
        "Pw",
    ]

    /// 返回脱敏后的 URL 字符串：把 `?api_key=xxx` 替换成 `?api_key=***`。
    public static func redactURL(_ urlString: String) -> String {
        var result = urlString
        for key in sensitiveURLKeys {
            let pattern = "(?i)(\(NSRegularExpression.escapedPattern(for: key)))=[^&]*"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "$1=***"
            )
        }
        return result
    }

    /// 把响应 `Data` 描述为可读字符串：优先美化 JSON，必要时截断。
    public static func describe(data: Data, maxLength: Int = 4000) -> String {
        if data.isEmpty {
            return "<empty>"
        }
        if let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            let sanitized = sanitize(obj)
            if let pretty = try? JSONSerialization.data(
                withJSONObject: sanitized,
                options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]
            ), let str = String(data: pretty, encoding: .utf8) {
                return truncate(str, max: maxLength, totalBytes: data.count)
            }
        }
        if let str = String(data: data, encoding: .utf8) {
            return truncate(str, max: maxLength, totalBytes: data.count)
        }
        return "<binary \(data.count) bytes>"
    }

    private static func sanitize(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var copy: [String: Any] = [:]
            copy.reserveCapacity(dict.count)
            for (k, v) in dict {
                if sensitiveJSONKeys.contains(k.lowercased()) {
                    copy[k] = "***"
                } else {
                    copy[k] = sanitize(v)
                }
            }
            return copy
        }
        if let arr = value as? [Any] {
            return arr.map(sanitize)
        }
        return value
    }

    private static func truncate(_ str: String, max: Int, totalBytes: Int) -> String {
        guard str.count > max else { return str }
        return String(str.prefix(max)) + "\n...[truncated, total \(totalBytes) bytes]"
    }
}

// MARK: - Shared Response Validation

/// 统一处理 Emby 接口非 2xx 响应：
/// - 401 / 403 → `NetworkError.authenticationFailed`
/// - 其它 → 带状态码与 body 前 200 字符的 `connectionFailed`
private func validateEmbyResponse(_ response: URLResponse, body: Data, context: String) throws {
    guard let httpResponse = response as? HTTPURLResponse else {
        throw NetworkError.connectionFailed("\(context): invalid response type")
    }
    if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
        VanmoLogger.network.error("[MediaServer] \(context) auth failed: status=\(httpResponse.statusCode)")
        throw NetworkError.authenticationFailed
    }
    guard (200...299).contains(httpResponse.statusCode) else {
        let preview = String(data: body, encoding: .utf8)?.prefix(200) ?? ""
        VanmoLogger.network.error("[MediaServer] \(context) failed: status=\(httpResponse.statusCode) body=\(preview)")
        throw NetworkError.connectionFailed("\(context) HTTP \(httpResponse.statusCode): \(preview)")
    }
}

// MARK: - Emby API Models

private struct EmbyAuthResponse: Decodable {
    let accessToken: String
    let user: EmbyUser

    enum CodingKeys: String, CodingKey {
        case accessToken = "AccessToken"
        case user = "User"
    }
}

private struct EmbyUser: Decodable {
    let id: String
    let name: String

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
    }
}

private struct EmbyItemsResponse: Decodable {
    let items: [EmbyItem]
    let totalRecordCount: Int

    enum CodingKeys: String, CodingKey {
        case items = "Items"
        case totalRecordCount = "TotalRecordCount"
    }
}

private struct EmbyItem: Decodable {
    let id: String
    let name: String
    let type: String
    let collectionType: String?
    let isFolder: Bool?
    let path: String?
    let size: Int64?
    let runTimeTicks: Int64?
    let imageTags: EmbyImageTags?
    let backdropImageTags: [String]?
    let parentBackdropItemId: String?
    let parentBackdropImageTags: [String]?
    let seriesId: String?
    let seriesPrimaryImageTag: String?
    let userData: EmbyListingUserData?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case type = "Type"
        case collectionType = "CollectionType"
        case isFolder = "IsFolder"
        case path = "Path"
        case size = "Size"
        case runTimeTicks = "RunTimeTicks"
        case imageTags = "ImageTags"
        case backdropImageTags = "BackdropImageTags"
        case parentBackdropItemId = "ParentBackdropItemId"
        case parentBackdropImageTags = "ParentBackdropImageTags"
        case seriesId = "SeriesId"
        case seriesPrimaryImageTag = "SeriesPrimaryImageTag"
        case userData = "UserData"
    }
}

private struct EmbyListingUserData: Decodable {
    let playbackPositionTicks: Int64?
    let played: Bool?

    enum CodingKeys: String, CodingKey {
        case playbackPositionTicks = "PlaybackPositionTicks"
        case played = "Played"
    }
}

// MARK: - Emby Media Detail Models

private struct EmbyMediaResponse: Decodable, Sendable {
    let items: [EmbyMediaDetail]
    let totalRecordCount: Int

    enum CodingKeys: String, CodingKey {
        case items = "Items"
        case totalRecordCount = "TotalRecordCount"
    }
}

private struct EmbyMediaDetail: Decodable, Sendable {
    let id: String
    let name: String
    let type: String
    let originalTitle: String?
    let overview: String?
    let productionYear: Int?
    let communityRating: Double?
    let officialRating: String?
    let runTimeTicks: Int64?
    let genres: [String]?
    let people: [EmbyPerson]?
    let providerIds: [String: String]?
    let imageTags: EmbyImageTags?
    let backdropImageTags: [String]?
    let parentBackdropItemId: String?
    let parentBackdropImageTags: [String]?
    let productionLocations: [String]?

    let seriesName: String?
    let seriesId: String?
    let parentIndexNumber: Int?
    let indexNumber: Int?
    let seriesPrimaryImageTag: String?
    let parentLogoImageTag: String?
    let parentLogoItemId: String?
    let mediaSources: [EmbyMediaSource]?
    let dateCreated: Date?
    let userData: EmbyUserData?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case type = "Type"
        case originalTitle = "OriginalTitle"
        case overview = "Overview"
        case productionYear = "ProductionYear"
        case communityRating = "CommunityRating"
        case officialRating = "OfficialRating"
        case runTimeTicks = "RunTimeTicks"
        case genres = "Genres"
        case people = "People"
        case providerIds = "ProviderIds"
        case imageTags = "ImageTags"
        case backdropImageTags = "BackdropImageTags"
        case parentBackdropItemId = "ParentBackdropItemId"
        case parentBackdropImageTags = "ParentBackdropImageTags"
        case productionLocations = "ProductionLocations"
        case seriesName = "SeriesName"
        case seriesId = "SeriesId"
        case parentIndexNumber = "ParentIndexNumber"
        case indexNumber = "IndexNumber"
        case seriesPrimaryImageTag = "SeriesPrimaryImageTag"
        case parentLogoImageTag = "ParentLogoImageTag"
        case parentLogoItemId = "ParentLogoItemId"
        case mediaSources = "MediaSources"
        case dateCreated = "DateCreated"
        case userData = "UserData"
    }
}

private struct EmbyUserData: Decodable, Sendable {
    let playbackPositionTicks: Int64?
    let isFavorite: Bool?
    let played: Bool?
    let lastPlayedDate: Date?

    enum CodingKeys: String, CodingKey {
        case playbackPositionTicks = "PlaybackPositionTicks"
        case isFavorite = "IsFavorite"
        case played = "Played"
        case lastPlayedDate = "LastPlayedDate"
    }
}

private struct EmbyVirtualFolder: Decodable {
    let name: String
    let id: String
    let collectionType: String?
    let primaryImageItemId: String?

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case id = "Id"
        case collectionType = "CollectionType"
        case primaryImageItemId = "PrimaryImageItemId"
    }
}

private struct EmbyMediaSource: Decodable, Sendable {
    let path: String?
    let container: String?
    let size: Int64?
    let width: Int?
    let height: Int?
    let bitrate: Int?
    let mediaStreams: [EmbyMediaStream]?

    enum CodingKeys: String, CodingKey {
        case path = "Path"
        case container = "Container"
        case size = "Size"
        case width = "Width"
        case height = "Height"
        case bitrate = "Bitrate"
        case mediaStreams = "MediaStreams"
    }
}

private struct EmbyMediaStream: Decodable, Sendable {
    let type: String?
    let width: Int?
    let height: Int?
    let videoRange: String?
    let videoRangeType: String?
    let colorTransfer: String?
    let codec: String?
    let profile: String?
    let bitDepth: Int?
    let bitRate: Int?
    let channels: Int?
    let language: String?
    let displayTitle: String?
    let title: String?

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case width = "Width"
        case height = "Height"
        case videoRange = "VideoRange"
        case videoRangeType = "VideoRangeType"
        case colorTransfer = "ColorTransfer"
        case codec = "Codec"
        case profile = "Profile"
        case bitDepth = "BitDepth"
        case bitRate = "BitRate"
        case channels = "Channels"
        case language = "Language"
        case displayTitle = "DisplayTitle"
        case title = "Title"
    }
}

private struct EmbyPerson: Decodable, Sendable {
    let id: String?
    let name: String
    let type: String
    let role: String?
    let primaryImageTag: String?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case type = "Type"
        case role = "Role"
        case primaryImageTag = "PrimaryImageTag"
    }
}

private struct EmbyImageTags: Decodable, Sendable {
    let primary: String?
    let logo: String?

    enum CodingKeys: String, CodingKey {
        case primary = "Primary"
        case logo = "Logo"
    }
}

// MARK: - Connection Helper

public enum EmbyConnectionHelper {
    public static func connect(_ connection: MediaServerConnectionSnapshot) async throws -> EmbyService {
        guard connection.type == .emby || connection.type == .jellyfin else {
            throw NetworkError.unsupportedProtocol
        }

        let service = EmbyService(
            type: connection.type,
            apiPrefix: connection.type == .jellyfin ? "" : "emby/"
        )

        if shouldTryStoredSession(type: connection.type, config: connection.config),
           let token = EmbyCredentialStore.token,
           let userId = EmbyCredentialStore.userId {
            service.restoreSession(config: connection.config, token: token, userId: userId)
            do {
                try await service.validateSession()
                VanmoLogger.network.info("[\(connection.type.displayName)] Reused stored session for snapshot")
                return service
            } catch let error as NetworkError {
                await service.disconnect()
                if case .authenticationFailed = error {
                    VanmoLogger.network.info("[\(connection.type.displayName)] Stored session expired for snapshot, fallback to re-auth")
                } else {
                    throw error
                }
            } catch {
                await service.disconnect()
                throw error
            }
        }

        try await service.connect(config: connection.config)
        return service
    }

    public static func connect(_ connection: SavedConnection) async throws -> EmbyService {
        guard connection.type == .emby || connection.type == .jellyfin else {
            throw NetworkError.unsupportedProtocol
        }

        let password = try KeychainManager.shared.loadString(for: "conn_\(connection.id)")
        let config = ConnectionConfig(from: connection, password: password)
        let service = EmbyService(
            type: connection.type,
            apiPrefix: connection.type == .jellyfin ? "" : "emby/"
        )

        if shouldTryStoredSession(connection: connection, config: config),
           let token = EmbyCredentialStore.token,
           let userId = EmbyCredentialStore.userId {
            service.restoreSession(config: config, token: token, userId: userId)
            do {
                try await service.validateSession()
                VanmoLogger.network.info("[\(connection.type.displayName)] Reused stored session for \(connection.name)")
                return service
            } catch let error as NetworkError {
                await service.disconnect()
                if case .authenticationFailed = error {
                    VanmoLogger.network.info("[\(connection.type.displayName)] Stored session expired for \(connection.name), fallback to re-auth")
                } else {
                    throw error
                }
            } catch {
                await service.disconnect()
                throw error
            }
        }

        try await service.connect(config: config)
        return service
    }

    private static func shouldTryStoredSession(
        connection: SavedConnection,
        config: ConnectionConfig
    ) -> Bool {
        shouldTryStoredSession(type: connection.type, config: config)
    }

    private static func shouldTryStoredSession(
        type: ConnectionType,
        config: ConnectionConfig
    ) -> Bool {
        guard let storedBaseURL = EmbyCredentialStore.baseURL else {
            return false
        }

        let expectedPrefix = type == .jellyfin ? "" : "emby/"
        guard EmbyCredentialStore.apiPrefix == expectedPrefix else {
            return false
        }

        return normalizedBaseURLString(for: config) == normalizeBaseURLString(storedBaseURL)
    }

    private static func normalizedBaseURLString(for config: ConnectionConfig) -> String {
        let host = config.host.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let raw: String
        if host.hasPrefix("http://") || host.hasPrefix("https://") {
            raw = host
        } else {
            let scheme = config.port == 443 ? "https" : "http"
            let portSuffix = (config.port == 80 || config.port == 443) ? "" : ":\(config.port)"
            raw = "\(scheme)://\(host)\(portSuffix)"
        }
        return normalizeBaseURLString(raw)
    }

    private static func normalizeBaseURLString(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
    }
}

public enum EmbyFavoriteUpdater {
    @MainActor
    public static func setFavorite(
        _ item: MediaItem,
        isFavorite: Bool,
        connection: MediaServerConnectionSnapshot? = nil
    ) async throws {
        guard let itemId = item.serverId else { return }
        if let connection {
            let service = try await EmbyConnectionHelper.connect(connection)
            defer { Task { await service.disconnect() } }
            try await service.setFavorite(itemId: itemId, isFavorite: isFavorite)
            return
        }

        guard let baseURLString = EmbyCredentialStore.baseURL,
              let token = EmbyCredentialStore.token,
              let userId = EmbyCredentialStore.userId,
              let baseURL = URL(string: baseURLString) else {
            throw NetworkError.notConnected
        }

        let service = EmbyService(
            type: EmbyCredentialStore.apiPrefix.isEmpty ? .jellyfin : .emby,
            apiPrefix: EmbyCredentialStore.apiPrefix
        )
        let config = ConnectionConfig(
            type: service.type,
            host: baseURL.absoluteString,
            username: nil,
            password: nil
        )
        service.restoreSession(config: config, token: token, userId: userId)
        try await service.setFavorite(itemId: itemId, isFavorite: isFavorite)
    }
}

// MARK: - Collection Folder Items Fetcher

public enum CollectionFolderItemsFetcher {
    public static func fetchPage(
        connection: SavedConnection,
        parentId: String,
        collectionType: EmbyCollectionType,
        startIndex: Int,
        pageSize: Int
    ) async throws -> ServerItemsPage {
        let service = try await EmbyConnectionHelper.connect(connection)
        defer { Task { await service.disconnect() } }
        return try await service.fetchCollectionFolderItems(
            parentId: parentId,
            collectionType: collectionType,
            startIndex: startIndex,
            pageSize: pageSize
        )
    }
}

// MARK: - Credential Store & On-Demand Episode Fetching

/// 跨调用点共享的 Emby/Jellyfin 会话凭据。
///
/// - `baseURL` 与 `apiPrefix` 不是 secret，走 UserDefaults。
/// - `token` 是 access token，必须存在 Keychain（SKILL 红线）。
///
/// 同一时刻只保存最近一次连接成功的服务器凭据；如果用户同时连接 Emby 和
/// Jellyfin，后连接者会覆盖前者，这是已知 trade-off（与 `EmbyEpisodeFetcher`
/// 这种全局静态调用的设计绑定）。
///
/// 为兼容老安装，第一次读 token 时会把残留在 UserDefaults 里的值迁移到
/// Keychain，并清掉 UserDefaults 副本。
public enum EmbyCredentialStore {
    private static let baseURLKey = "emby.baseURL"
    private static let apiPrefixKey = "emby.apiPrefix"
    private static let userIdKey = "emby.userId"
    private static let legacyTokenKey = "emby.accessToken"
    private static let tokenKeychainAccount = "emby.accessToken"

    public static func save(baseURL: String, token: String, apiPrefix: String, userId: String) {
        UserDefaults.standard.set(baseURL, forKey: baseURLKey)
        UserDefaults.standard.set(apiPrefix, forKey: apiPrefixKey)
        UserDefaults.standard.set(userId, forKey: userIdKey)
        do {
            try KeychainManager.shared.save(token, for: tokenKeychainAccount)
            UserDefaults.standard.removeObject(forKey: legacyTokenKey)
        } catch {
            VanmoLogger.network.error("[MediaServer] Failed to persist access token to Keychain: \(error.localizedDescription)")
        }
    }

    public static var baseURL: String? {
        UserDefaults.standard.string(forKey: baseURLKey)
    }

    /// 当前活跃服务器的 API 前缀。老安装无该字段，回退到 `"emby/"`。
    public static var apiPrefix: String {
        UserDefaults.standard.string(forKey: apiPrefixKey) ?? "emby/"
    }

    public static var userId: String? {
        UserDefaults.standard.string(forKey: userIdKey)
    }

    public static var token: String? {
        if let stored = try? KeychainManager.shared.loadString(for: tokenKeychainAccount) {
            return stored
        }
        // 从老版本 UserDefaults 迁移过来。
        if let legacy = UserDefaults.standard.string(forKey: legacyTokenKey) {
            try? KeychainManager.shared.save(legacy, for: tokenKeychainAccount)
            UserDefaults.standard.removeObject(forKey: legacyTokenKey)
            return legacy
        }
        return nil
    }

    public static func clear() {
        UserDefaults.standard.removeObject(forKey: baseURLKey)
        UserDefaults.standard.removeObject(forKey: apiPrefixKey)
        UserDefaults.standard.removeObject(forKey: userIdKey)
        UserDefaults.standard.removeObject(forKey: legacyTokenKey)
        try? KeychainManager.shared.delete(for: tokenKeychainAccount)
    }
}

// MARK: - Child Items (Folder / Season navigation)

public enum EmbyChildItemsFetcher {
    public static func fetchChildren(
        parentId: String,
        connection: MediaServerConnectionSnapshot
    ) async throws -> [ServerMediaItem] {
        let service = try await EmbyConnectionHelper.connect(connection)
        defer { Task { await service.disconnect() } }
        return try await fetchChildren(parentId: parentId, context: service.makeSessionContext())
    }

    public static func fetchChildren(parentId: String) async throws -> [ServerMediaItem] {
        guard let baseURLStr = EmbyCredentialStore.baseURL,
              let token = EmbyCredentialStore.token,
              let userId = EmbyCredentialStore.userId,
              let baseURL = URL(string: baseURLStr) else {
            throw NetworkError.notConnected
        }
        return try await fetchChildren(
            parentId: parentId,
            context: EmbySessionContext(
                type: EmbyCredentialStore.apiPrefix.isEmpty ? .jellyfin : .emby,
                baseURL: baseURL,
                apiPrefix: EmbyCredentialStore.apiPrefix,
                token: token,
                userId: userId
            )
        )
    }

    private static func fetchChildren(parentId: String, context: EmbySessionContext) async throws -> [ServerMediaItem] {
        var components = URLComponents(
            url: context.baseURL.appendingPathComponent("\(context.apiPrefix)Users/\(context.userId)/Items"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "ParentId", value: parentId),
            URLQueryItem(name: "Fields", value: "Overview,Genres,People,ProductionYear,ProviderIds,OriginalTitle,RunTimeTicks,MediaSources,MediaStreams,OfficialRating,ProductionLocations,SeriesName,SeriesId,ParentIndexNumber,IndexNumber,UserData"),
            URLQueryItem(name: "SortBy", value: "SortName"),
            URLQueryItem(name: "SortOrder", value: "Ascending"),
            URLQueryItem(name: "api_key", value: context.token),
        ]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        VanmoLogger.network.info("[MediaServer] Fetching children for parent \(parentId)")

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue(context.token, forHTTPHeaderField: "X-Emby-Token")

        let (data, response) = try await URLSession.shared.data(for: request)

        try validateEmbyResponse(response, body: data, context: "fetch child items")

        let result = try JSONDecoder().decode(EmbyMediaResponse.self, from: data)
        let mapped = result.items.compactMap { item in
            EmbyItemMapper.map(
                item,
                baseURL: context.baseURL,
                apiPrefix: context.apiPrefix,
                token: context.token
            )
        }
        VanmoLogger.network.info("[MediaServer] Fetched \(mapped.count) children for parent \(parentId)")
        return mapped
    }
}

public enum EmbyItemDetailFetcher {
    private static let detailItemFields =
        "Overview,Genres,People,ProductionYear,ProviderIds,OriginalTitle,RunTimeTicks,MediaSources,MediaStreams,OfficialRating,ProductionLocations,SeriesName,SeriesId,ParentIndexNumber,IndexNumber,UserData"

    public static func fetchDetail(itemId: String, connection: MediaServerConnectionSnapshot) async throws -> ServerMediaItem {
        let service = try await EmbyConnectionHelper.connect(connection)
        defer { Task { await service.disconnect() } }
        return try await fetchDetail(itemId: itemId, context: service.makeSessionContext())
    }

    public static func fetchDetail(itemId: String) async throws -> ServerMediaItem {
        guard let baseURLStr = EmbyCredentialStore.baseURL,
              let token = EmbyCredentialStore.token,
              let userId = EmbyCredentialStore.userId,
              let baseURL = URL(string: baseURLStr) else {
            throw NetworkError.notConnected
        }
        return try await fetchDetail(
            itemId: itemId,
            context: EmbySessionContext(
                type: EmbyCredentialStore.apiPrefix.isEmpty ? .jellyfin : .emby,
                baseURL: baseURL,
                apiPrefix: EmbyCredentialStore.apiPrefix,
                token: token,
                userId: userId
            )
        )
    }

    private static func fetchDetail(itemId: String, context: EmbySessionContext) async throws -> ServerMediaItem {
        var components = URLComponents(
            url: context.baseURL.appendingPathComponent("\(context.apiPrefix)Users/\(context.userId)/Items/\(itemId)"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "Fields", value: detailItemFields),
            URLQueryItem(name: "api_key", value: context.token),
        ]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        VanmoLogger.network.info("[MediaServer] Fetching item detail for \(itemId)")

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(context.token, forHTTPHeaderField: "X-Emby-Token")

        let (data, response) = try await URLSession.shared.data(for: request)

        try validateEmbyResponse(response, body: data, context: "fetch item detail")

        let detail = try EmbyService.makeJSONDecoder().decode(EmbyMediaDetail.self, from: data)
        guard let mapped = EmbyItemMapper.map(
            detail,
            baseURL: context.baseURL,
            apiPrefix: context.apiPrefix,
            token: context.token
        ) else {
            throw NetworkError.transferFailed("无法解析媒体详情")
        }

        return mapped
    }
}

public enum EmbyIntroMarkerFetcher {
    public static func fetchWindow(
        itemId: String,
        connection: MediaServerConnectionSnapshot
    ) async throws -> IntroSkipWindow? {
        let service = try await EmbyConnectionHelper.connect(connection)
        defer { Task { await service.disconnect() } }
        return try await fetchWindow(itemId: itemId, context: try service.makeSessionContext())
    }

    private static func fetchWindow(
        itemId: String,
        context: EmbySessionContext
    ) async throws -> IntroSkipWindow? {
        var components = URLComponents(
            url: context.baseURL.appendingPathComponent("\(context.apiPrefix)Users/\(context.userId)/Items/\(itemId)"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "Fields", value: "Chapters"),
            URLQueryItem(name: "api_key", value: context.token),
        ]
        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(context.token, forHTTPHeaderField: "X-Emby-Token")
        let (data, response) = try await URLSession.shared.data(for: request)
        try validateEmbyResponse(response, body: data, context: "fetch intro chapters")
        return try IntroMarkerParser.embyWindow(from: data)
    }
}

public enum EmbyCollectionsFetcher {
    public static func fetchCollections(
        containing itemId: String,
        connection: MediaServerConnectionSnapshot
    ) async throws -> [ServerMediaItem] {
        let service = try await EmbyConnectionHelper.connect(connection)
        defer { Task { await service.disconnect() } }
        return try await fetchCollections(containing: itemId, context: service.makeSessionContext())
    }

    public static func fetchCollections(containing itemId: String) async throws -> [ServerMediaItem] {
        guard let baseURLStr = EmbyCredentialStore.baseURL,
              let token = EmbyCredentialStore.token,
              let userId = EmbyCredentialStore.userId,
              let baseURL = URL(string: baseURLStr) else {
            throw NetworkError.notConnected
        }
        return try await fetchCollections(
            containing: itemId,
            context: EmbySessionContext(
                type: EmbyCredentialStore.apiPrefix.isEmpty ? .jellyfin : .emby,
                baseURL: baseURL,
                apiPrefix: EmbyCredentialStore.apiPrefix,
                token: token,
                userId: userId
            )
        )
    }

    private static func fetchCollections(containing itemId: String, context: EmbySessionContext) async throws -> [ServerMediaItem] {
        let boxSets = try await fetchBoxSets(context: context)
        guard boxSets.isEmpty == false else { return [] }

        var matches: [EmbyMediaDetail] = []
        await withTaskGroup(of: EmbyMediaDetail?.self) { group in
            var iterator = boxSets.makeIterator()
            let maxConcurrentChecks = 6

            for _ in 0..<maxConcurrentChecks {
                guard let boxSet = iterator.next() else { break }
                group.addTask {
                    await contains(itemId: itemId, in: boxSet, context: context) ? boxSet : nil
                }
            }

            while let match = await group.next() {
                if let match {
                    matches.append(match)
                }
                if let next = iterator.next() {
                    group.addTask {
                        await contains(itemId: itemId, in: next, context: context) ? next : nil
                    }
                }
            }
        }

        return matches.compactMap { boxSet in
            EmbyItemMapper.map(
                boxSet,
                baseURL: context.baseURL,
                apiPrefix: context.apiPrefix,
                token: context.token
            )
        }
    }

    private static func fetchBoxSets(context: EmbySessionContext) async throws -> [EmbyMediaDetail] {
        var components = URLComponents(
            url: context.baseURL.appendingPathComponent("\(context.apiPrefix)Users/\(context.userId)/Items"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: "BoxSet"),
            URLQueryItem(name: "Fields", value: "Overview,PrimaryImageAspectRatio,ImageTags,ChildCount"),
            URLQueryItem(name: "SortBy", value: "SortName"),
            URLQueryItem(name: "SortOrder", value: "Ascending"),
            URLQueryItem(name: "api_key", value: context.token),
        ]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(context.token, forHTTPHeaderField: "X-Emby-Token")

        let (data, response) = try await URLSession.shared.data(for: request)

        try validateEmbyResponse(response, body: data, context: "fetch box sets")

        let result = try EmbyService.makeJSONDecoder().decode(EmbyMediaResponse.self, from: data)
        return result.items
    }

    private static func contains(
        itemId: String,
        in boxSet: EmbyMediaDetail,
        context: EmbySessionContext
    ) async -> Bool {
        var components = URLComponents(
            url: context.baseURL.appendingPathComponent("\(context.apiPrefix)Users/\(context.userId)/Items"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "ParentId", value: boxSet.id),
            URLQueryItem(name: "Ids", value: itemId),
            URLQueryItem(name: "Limit", value: "1"),
            URLQueryItem(name: "api_key", value: context.token),
        ]

        guard let url = components.url else { return false }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue(context.token, forHTTPHeaderField: "X-Emby-Token")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            try validateEmbyResponse(response, body: data, context: "check box set membership")
            let result = try EmbyService.makeJSONDecoder().decode(EmbyMediaResponse.self, from: data)
            return result.items.isEmpty == false
        } catch {
            VanmoLogger.network.error("[MediaServer] BoxSet membership check failed: \(error.localizedDescription)")
            return false
        }
    }
}

public struct EpisodeInfo: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let seasonNumber: Int
    public let episodeNumber: Int
    public let duration: TimeInterval
    public let overview: String?
    public let streamURL: URL
    public let backdropURL: URL?
    public let fileSize: Int64
    public let originalFileName: String?
    public let container: String?
    public let remotePath: String?
    public let videoWidth: Int?
    public let videoHeight: Int?
    public let videoCodec: String?
    public let videoBitDepth: Int?
    public let bitRate: Int?
    public let dynamicRange: String?
    public let audioTracks: [AudioTrackInfo]
    public let lastPlaybackPosition: TimeInterval
    public let isWatched: Bool

    public init(
        id: String,
        title: String,
        seasonNumber: Int,
        episodeNumber: Int,
        duration: TimeInterval,
        overview: String?,
        streamURL: URL,
        backdropURL: URL?,
        fileSize: Int64 = 0,
        originalFileName: String? = nil,
        container: String? = nil,
        remotePath: String? = nil,
        videoWidth: Int? = nil,
        videoHeight: Int? = nil,
        videoCodec: String? = nil,
        videoBitDepth: Int? = nil,
        bitRate: Int? = nil,
        dynamicRange: String? = nil,
        audioTracks: [AudioTrackInfo] = [],
        lastPlaybackPosition: TimeInterval = 0,
        isWatched: Bool = false
    ) {
        self.id = id; self.title = title; self.seasonNumber = seasonNumber; self.episodeNumber = episodeNumber
        self.duration = duration; self.overview = overview; self.streamURL = streamURL; self.backdropURL = backdropURL
        self.fileSize = fileSize; self.originalFileName = originalFileName; self.container = container
        self.remotePath = remotePath
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.videoCodec = videoCodec
        self.videoBitDepth = videoBitDepth
        self.bitRate = bitRate
        self.dynamicRange = dynamicRange
        self.audioTracks = audioTracks
        self.lastPlaybackPosition = lastPlaybackPosition
        self.isWatched = isWatched
    }
}

public struct EpisodePage: Sendable {
    public let items: [EpisodeInfo]
    public let totalRecordCount: Int
    public let rawItemCount: Int

    public init(items: [EpisodeInfo], totalRecordCount: Int, rawItemCount: Int? = nil) {
        self.items = items
        self.totalRecordCount = totalRecordCount
        self.rawItemCount = rawItemCount ?? items.count
    }
}

/// 季信息。`serverId` 为服务端季 ID（Emby Season Id / Plex season ratingKey）。
public struct SeasonInfo: Identifiable, Sendable {
    public var id: Int { seasonNumber }
    public let seasonNumber: Int
    public let serverId: String?

    public init(seasonNumber: Int, serverId: String? = nil) {
        self.seasonNumber = seasonNumber
        self.serverId = serverId
    }
}

public enum EmbyEpisodeFetcher {
    public static func fetchEpisodes(seriesId: String, connection: MediaServerConnectionSnapshot) async throws -> [EpisodeInfo] {
        let service = try await EmbyConnectionHelper.connect(connection)
        defer { Task { await service.disconnect() } }
        return try await fetchAllEpisodes(seriesId: seriesId, context: service.makeSessionContext())
    }

    public static func fetchEpisodes(seriesId: String) async throws -> [EpisodeInfo] {
        try await fetchAllEpisodes(seriesId: seriesId, context: try credentialContext())
    }

    private static func fetchAllEpisodes(seriesId: String, context: EmbySessionContext) async throws -> [EpisodeInfo] {
        var all: [EpisodeInfo] = []
        var startIndex = 0
        let pageSize = 200
        while true {
            let page = try await fetchEpisodesPage(
                seriesId: seriesId,
                season: nil,
                startIndex: startIndex,
                pageSize: pageSize,
                context: context
            )
            all.append(contentsOf: page.items)
            let consumed = max(page.rawItemCount, page.items.count)
            startIndex += consumed
            if consumed == 0 || startIndex >= page.totalRecordCount {
                break
            }
        }
        return all
    }

    public static func fetchSeasons(
        seriesId: String,
        connection: MediaServerConnectionSnapshot
    ) async throws -> [SeasonInfo] {
        let service = try await EmbyConnectionHelper.connect(connection)
        defer { Task { await service.disconnect() } }
        return try await fetchSeasons(seriesId: seriesId, context: service.makeSessionContext())
    }

    public static func fetchSeasons(seriesId: String) async throws -> [SeasonInfo] {
        try await fetchSeasons(seriesId: seriesId, context: try credentialContext())
    }

    public static func fetchEpisodesPage(
        seriesId: String,
        season: Int,
        startIndex: Int,
        pageSize: Int,
        connection: MediaServerConnectionSnapshot
    ) async throws -> EpisodePage {
        let service = try await EmbyConnectionHelper.connect(connection)
        defer { Task { await service.disconnect() } }
        return try await fetchEpisodesPage(
            seriesId: seriesId,
            season: season,
            startIndex: startIndex,
            pageSize: pageSize,
            context: service.makeSessionContext()
        )
    }

    public static func fetchEpisodesPage(
        seriesId: String,
        season: Int,
        startIndex: Int,
        pageSize: Int
    ) async throws -> EpisodePage {
        try await fetchEpisodesPage(
            seriesId: seriesId,
            season: season,
            startIndex: startIndex,
            pageSize: pageSize,
            context: try credentialContext()
        )
    }

    private static func credentialContext() throws -> EmbySessionContext {
        guard let baseURLStr = EmbyCredentialStore.baseURL,
              let token = EmbyCredentialStore.token,
              let baseURL = URL(string: baseURLStr) else {
            throw NetworkError.notConnected
        }
        return EmbySessionContext(
            type: EmbyCredentialStore.apiPrefix.isEmpty ? .jellyfin : .emby,
            baseURL: baseURL,
            apiPrefix: EmbyCredentialStore.apiPrefix,
            token: token,
            userId: EmbyCredentialStore.userId ?? ""
        )
    }

    private static func fetchSeasons(seriesId: String, context: EmbySessionContext) async throws -> [SeasonInfo] {
        var components = URLComponents(
            url: context.baseURL.appendingPathComponent("\(context.apiPrefix)Shows/\(seriesId)/Seasons"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "Fields", value: "IndexNumber"),
            URLQueryItem(name: "api_key", value: context.token),
        ]

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        VanmoLogger.network.info("[MediaServer] Fetching seasons for series \(seriesId)")

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(context.token, forHTTPHeaderField: "X-Emby-Token")

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateEmbyResponse(response, body: data, context: "fetch seasons")

        let result = try JSONDecoder().decode(EmbyMediaResponse.self, from: data)
        let seasons = result.items.compactMap { item -> SeasonInfo? in
            guard let number = item.indexNumber else { return nil }
            return SeasonInfo(seasonNumber: number, serverId: item.id)
        }
        .sorted { $0.seasonNumber < $1.seasonNumber }

        VanmoLogger.network.info("[MediaServer] Fetched \(seasons.count) seasons for series \(seriesId)")
        return seasons
    }

    private static func fetchEpisodesPage(
        seriesId: String,
        season: Int?,
        startIndex: Int,
        pageSize: Int,
        context: EmbySessionContext
    ) async throws -> EpisodePage {
        var components = URLComponents(
            url: context.baseURL.appendingPathComponent("\(context.apiPrefix)Shows/\(seriesId)/Episodes"),
            resolvingAgainstBaseURL: false
        )!
        var queryItems = [
            URLQueryItem(name: "Fields", value: "Overview,RunTimeTicks,BackdropImageTags,ImageTags,MediaSources,MediaStreams,OfficialRating,UserData"),
            URLQueryItem(name: "EnableUserData", value: "true"),
            URLQueryItem(name: "StartIndex", value: String(startIndex)),
            URLQueryItem(name: "Limit", value: String(pageSize)),
            URLQueryItem(name: "api_key", value: context.token),
        ]
        if let season {
            queryItems.insert(URLQueryItem(name: "Season", value: String(season)), at: 0)
        }
        components.queryItems = queryItems

        guard let url = components.url else {
            throw NetworkError.invalidURL
        }

        let seasonLabel = season.map(String.init) ?? "all"
        VanmoLogger.network.info(
            "[MediaServer] Fetching episodes series=\(seriesId) season=\(seasonLabel) start=\(startIndex) limit=\(pageSize)"
        )

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(context.token, forHTTPHeaderField: "X-Emby-Token")

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateEmbyResponse(response, body: data, context: "fetch episodes")

        let result = try JSONDecoder().decode(EmbyMediaResponse.self, from: data)
        let items = result.items.compactMap { mapEpisode($0, context: context) }

        VanmoLogger.network.info(
            "[MediaServer] Fetched \(items.count) episodes (raw=\(result.items.count), total=\(result.totalRecordCount)) series=\(seriesId) season=\(seasonLabel)"
        )

        return EpisodePage(
            items: items,
            totalRecordCount: result.totalRecordCount,
            rawItemCount: result.items.count
        )
    }

    private static func mapEpisode(_ item: EmbyMediaDetail, context: EmbySessionContext) -> EpisodeInfo? {
        guard let season = item.parentIndexNumber,
              let episode = item.indexNumber else { return nil }

        let duration: TimeInterval = if let ticks = item.runTimeTicks {
            Double(ticks) / 10_000_000.0
        } else {
            0
        }

        let baseURLStr = context.baseURL.absoluteString
        let streamURL = URL(
            string: "\(baseURLStr)/\(context.apiPrefix)Videos/\(item.id)/stream?static=true&api_key=\(context.token)"
        )!

        let backdropURL: URL? = if let backdrops = item.backdropImageTags, !backdrops.isEmpty {
            URL(
                string: "\(baseURLStr)/\(context.apiPrefix)Items/\(item.id)/Images/Backdrop?maxWidth=1280&quality=80&api_key=\(context.token)"
            )
        } else if item.imageTags?.primary != nil {
            URL(
                string: "\(baseURLStr)/\(context.apiPrefix)Items/\(item.id)/Images/Primary?maxWidth=1280&quality=80&api_key=\(context.token)"
            )
        } else {
            nil
        }

        let source = item.mediaSources?.first
        let videoSize = EmbyItemMapper.videoDimensions(from: source)
        let videoStream = EmbyItemMapper.primaryVideoStream(from: source)
        let playbackPosition: TimeInterval = if let ticks = item.userData?.playbackPositionTicks {
            Double(ticks) / 10_000_000.0
        } else {
            0
        }
        return EpisodeInfo(
            id: item.id,
            title: item.name,
            seasonNumber: season,
            episodeNumber: episode,
            duration: duration,
            overview: item.overview,
            streamURL: streamURL,
            backdropURL: backdropURL,
            fileSize: source?.size ?? 0,
            originalFileName: source?.path.flatMap(EmbyService.extractFileName(from:)),
            container: source?.container,
            remotePath: item.id,
            videoWidth: videoSize.width,
            videoHeight: videoSize.height,
            videoCodec: MediaCapabilityTags.normalizedVideoCodec(videoStream?.codec),
            videoBitDepth: EmbyItemMapper.resolvedBitDepth(from: videoStream),
            bitRate: source?.bitrate ?? videoStream?.bitRate,
            dynamicRange: EmbyItemMapper.resolvedDynamicRange(from: source),
            audioTracks: EmbyItemMapper.mappedAudioTracks(from: source),
            lastPlaybackPosition: playbackPosition,
            isWatched: item.userData?.played ?? false
        )
    }
}
