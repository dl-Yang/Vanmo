import SwiftUI
import SwiftData
import Combine
import VanmoCore

struct SearchResultSection: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let items: [SearchResultItem]
}

struct SearchResultItem: Identifiable {
    let id: String
    let item: MediaItem
    let isRemoteResult: Bool
}

@MainActor
final class MacSearchViewModel: ObservableObject {
    @Published var searchText = ""
    @Published private(set) var results: [MediaItem] = []
    @Published private(set) var sections: [SearchResultSection] = []
    @Published private(set) var isSearching = false
    @Published private(set) var searchedSourceCount = 0
    @Published private(set) var recentSearches: [String] = []

    private var modelContext: ModelContext?
    private var connectionSnapshots: [SearchConnectionSnapshot] = []
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = UUID()
    private let servicePool = MacSearchServicePool()
    private let maxConcurrentRemoteSearches = 4
    private static let recentSearchesKey = "search.recentQueries"
    private static let maxRecentSearches = 8

    init() {
        recentSearches = UserDefaults.standard.stringArray(forKey: Self.recentSearchesKey) ?? []
    }

    func recordRecentSearch(_ rawQuery: String) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        var updated = recentSearches.filter { $0.caseInsensitiveCompare(query) != .orderedSame }
        updated.insert(query, at: 0)
        if updated.count > Self.maxRecentSearches {
            updated = Array(updated.prefix(Self.maxRecentSearches))
        }
        recentSearches = updated
        UserDefaults.standard.set(updated, forKey: Self.recentSearchesKey)
    }

    func removeRecentSearch(_ query: String) {
        let updated = recentSearches.filter { $0.caseInsensitiveCompare(query) != .orderedSame }
        guard updated.count != recentSearches.count else { return }
        recentSearches = updated
        if updated.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.recentSearchesKey)
        } else {
            UserDefaults.standard.set(updated, forKey: Self.recentSearchesKey)
        }
    }

    func clearRecentSearches() {
        recentSearches = []
        UserDefaults.standard.removeObject(forKey: Self.recentSearchesKey)
    }

    deinit {
        searchTask?.cancel()
        let pool = servicePool
        Task { await pool.invalidateAll() }
    }

    func setModelContext(_ context: ModelContext) {
        self.modelContext = context
    }

    func setConnections(_ connections: [SavedConnection]) {
        connectionSnapshots = connections.map { connection in
            let password = connection.type == .localFolder
                ? nil
                : try? KeychainManager.shared.loadString(for: "conn_\(connection.id)")
            return SearchConnectionSnapshot(connection: connection, password: password)
        }
        let pool = servicePool
        let snapshots = connectionSnapshots
        Task { await pool.retainOnly(snapshots) }
    }

    /// 删除连接前同步剔除搜索结果中的 MediaItem，避免 detach 后读属性崩溃。
    func removeResults(forConnectionId connectionId: UUID) {
        searchTask?.cancel()
        searchTask = nil
        searchGeneration = UUID()
        isSearching = false

        connectionSnapshots.removeAll { $0.id == connectionId }
        let pool = servicePool
        Task { await pool.invalidate(connectionId) }
        let nextSections = sections.compactMap { section -> SearchResultSection? in
            let items = section.items.filter { item in
                guard !item.item.isDeleted else { return false }
                return item.item.sourceConnectionId != connectionId
            }
            guard !items.isEmpty else { return nil }
            return SearchResultSection(
                id: section.id,
                title: section.title,
                subtitle: section.subtitle,
                items: items
            )
        }
        sections = nextSections
        results = nextSections.flatMap { section in section.items.map(\.item) }
        searchedSourceCount = nextSections.count
    }

    func search() {
        searchTask?.cancel()
        let generation = UUID()
        searchGeneration = generation

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            results = []
            sections = []
            searchedSourceCount = 0
            isSearching = false
            return
        }

        // 同步进入搜索态并清空旧关键词结果，避免首字符闪现空态或防抖期间带着新“搜索中”提示展示旧结果。
        isSearching = true
        sections = []
        results = []
        searchedSourceCount = 0

        searchTask = Task {
            defer {
                if isCurrentSearch(generation) {
                    isSearching = false
                }
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, isCurrentSearch(generation) else { return }
            await searchAll(query, generation: generation)
        }
    }

    private func searchAll(
        _ query: String,
        generation: UUID
    ) async {
        let localSections = searchLibrary(query)
        guard !Task.isCancelled, isCurrentSearch(generation) else { return }
        publish(localSections)

        var remotePayloads: [RemoteSearchPayload] = []
        await searchRemoteConnections(query) { payload in
            guard !Task.isCancelled, isCurrentSearch(generation) else { return }
            remotePayloads.append(payload)
            remotePayloads.sort { $0.sourceName.localizedStandardCompare($1.sourceName) == .orderedAscending }
            let remoteSections = remotePayloads.compactMap { makeRemoteSection(from: $0) }
            publish(localSections + remoteSections)
        }
    }

    private func publish(_ candidateSections: [SearchResultSection]) {
        let nextSections = mergedSections(candidateSections).filter { !$0.items.isEmpty }
        sections = nextSections
        results = nextSections.flatMap { section in section.items.map(\.item) }
        searchedSourceCount = nextSections.count
    }

    private func isCurrentSearch(_ generation: UUID) -> Bool {
        searchGeneration == generation
    }

    private func searchLibrary(_ query: String) -> [SearchResultSection] {
        guard let context = modelContext else { return [] }
        do {
            let descriptor = FetchDescriptor<MediaItem>()
            let allItems = try context.fetch(descriptor)
            let lowered = query.lowercased()
            let matchedItems = allItems.filter { item in
                guard item.isInLibrary, !DirectLinkLibrary.isDirectLink(item) else { return false }
                return item.title.lowercased().contains(lowered) ||
                (item.originalTitle?.lowercased().contains(lowered) ?? false) ||
                (item.director?.lowercased().contains(lowered) ?? false) ||
                item.cast.contains { $0.lowercased().contains(lowered) } ||
                item.genres.contains { $0.lowercased().contains(lowered) }
            }

            let grouped: [UUID?: [MediaItem]] = Dictionary(grouping: matchedItems) { item in
                item.sourceConnectionId
            }
            let snapshotsById = Dictionary(uniqueKeysWithValues: connectionSnapshots.map { ($0.id, $0) })

            let sortedSourceIds: [UUID?] = grouped.keys.sorted { lhs, rhs in
                localSourceSort(lhs, rhs)
            }
            let sections: [SearchResultSection] = sortedSourceIds.compactMap { sourceId -> SearchResultSection? in
                guard let groupItems = grouped[sourceId] else { return nil }
                let items = deduplicated(groupItems).map { item in
                    SearchResultItem(
                        id: "local-\(item.id.uuidString)",
                        item: item,
                        isRemoteResult: false
                    )
                }
                guard !items.isEmpty else { return nil }

                let snapshot = sourceId.flatMap { snapshotsById[$0] }
                return SearchResultSection(
                    id: sourceSectionId(sourceId),
                    title: snapshot?.name ?? localSourceTitle(for: sourceId),
                    subtitle: snapshot.map { "已同步媒体 · \($0.type.displayName)" } ?? L10n.tr("已同步媒体"),
                    items: items
                )
            }
            return sections
        } catch {
            return []
        }
    }

    private func localSourceSort(_ lhs: UUID?, _ rhs: UUID?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return false
        case (nil, _):
            return true
        case (_, nil):
            return false
        case let (lhs?, rhs?):
            return sourceName(for: lhs).localizedStandardCompare(sourceName(for: rhs)) == .orderedAscending
        }
    }

    private func sourceName(for id: UUID) -> String {
        connectionSnapshots.first { $0.id == id }?.name ?? id.uuidString
    }

    private func localSourceTitle(for sourceId: UUID?) -> String {
        sourceId == nil ? L10n.tr("本地媒体库") : L10n.tr("已同步来源")
    }

    private func sourceSectionId(_ sourceId: UUID?) -> String {
        if let sourceId {
            return "source-\(sourceId.uuidString)"
        }
        return "source-local-library"
    }

    private func deduplicated(_ items: [MediaItem]) -> [MediaItem] {
        var seenKeys: Set<String> = []
        return items.filter { item in
            let key = [
                item.displayTitle.lowercased(),
                item.year.map(String.init) ?? "",
                item.duration > 0 ? String(Int(item.duration)) : "",
            ].joined(separator: "|")
            return seenKeys.insert(key).inserted
        }
    }

    private func searchRemoteConnections(
        _ query: String,
        onPayload: (RemoteSearchPayload) -> Void
    ) async {
        let snapshots = connectionSnapshots.filter(\.isSearchEligible)
        guard !snapshots.isEmpty else { return }
        let pool = servicePool

        await withTaskGroup(of: RemoteSearchPayload?.self) { group in
            var iterator = snapshots.makeIterator()
            for _ in 0..<maxConcurrentRemoteSearches {
                guard let snapshot = iterator.next() else { break }
                group.addTask {
                    await Self.remoteSearchPayload(query: query, snapshot: snapshot, pool: pool)
                }
            }

            while let payload = await group.next() {
                if let payload, !Task.isCancelled {
                    onPayload(payload)
                }
                if let snapshot = iterator.next() {
                    group.addTask {
                        await Self.remoteSearchPayload(query: query, snapshot: snapshot, pool: pool)
                    }
                }
            }
        }
    }

    private nonisolated static func remoteSearchPayload(
        query: String,
        snapshot: SearchConnectionSnapshot,
        pool: MacSearchServicePool
    ) async -> RemoteSearchPayload? {
        do {
            try await pool.acquireLease(for: snapshot.id)
        } catch {
            return nil
        }
        defer {
            Task { await pool.releaseLease(for: snapshot.id) }
        }

        let lease: MacSearchServiceLease
        do {
            try Task.checkCancellation()
            lease = try await pool.service(for: snapshot, forceReconnect: false)
        } catch {
            return nil
        }

        do {
            return try await fetchRemotePayload(query: query, snapshot: snapshot, service: lease.service)
        } catch is CancellationError {
            return nil
        } catch {
            // 只有复用的旧会话才可能是过期（token 失效、SMB 断链）；新建连接失败不再重试，避免离线或密码错误时代价翻倍。
            guard lease.isReused, !Task.isCancelled,
                  let fresh = try? await pool.service(for: snapshot, forceReconnect: true) else { return nil }
            return try? await fetchRemotePayload(query: query, snapshot: snapshot, service: fresh.service)
        }
    }

    private nonisolated static func fetchRemotePayload(
        query: String,
        snapshot: SearchConnectionSnapshot,
        service: RemoteFileService
    ) async throws -> RemoteSearchPayload? {
        try Task.checkCancellation()

        if let provider = service as? MediaSearchProviding {
            let items = try await provider.searchMedia(query: query, limit: 30)
            return RemoteSearchPayload(
                connectionId: snapshot.id,
                sourceName: snapshot.name,
                sourceSubtitle: snapshot.type.displayName,
                serverItems: items,
                files: []
            )
        }

        guard snapshot.isFileSearchable else { return nil }

        let rootPath = (snapshot.path?.isEmpty == false ? snapshot.path : nil) ?? "/"
        let matches = try await service.search(query: query, path: rootPath, maxDepth: 2, limit: 40)
        let fileHits = await fileHits(from: matches.filter(\.isVideo), service: service)
        return RemoteSearchPayload(
            connectionId: snapshot.id,
            sourceName: snapshot.name,
            sourceSubtitle: snapshot.type.displayName,
            serverItems: [],
            files: fileHits
        )
    }

    private nonisolated static func fileHits(
        from files: [RemoteFile],
        service: RemoteFileService
    ) async -> [RemoteFileHit] {
        var hits: [RemoteFileHit] = []
        for file in files {
            do {
                try Task.checkCancellation()
                let streamURL = PlaybackURLResolver.storageURL(for: file, service: service)
                hits.append(
                    RemoteFileHit(
                        name: file.name,
                        path: file.path,
                        size: file.size,
                        streamURL: streamURL
                    )
                )
            } catch is CancellationError {
                break
            } catch {
                continue
            }
        }
        return hits.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func makeRemoteSection(from payload: RemoteSearchPayload) -> SearchResultSection? {
        let serverItems = payload.serverItems.map { serverItem -> SearchResultItem in
            let item = ServerMediaItemMapper.makeMediaItem(from: serverItem)
            item.sourceConnectionId = payload.connectionId
            return SearchResultItem(
                id: "server-\(payload.connectionId.uuidString)-\(serverItem.serverId)",
                item: item,
                isRemoteResult: true
            )
        }

        let fileItems = payload.files.map { hit -> SearchResultItem in
            let item = makeMediaItem(from: hit, connectionId: payload.connectionId)
            return SearchResultItem(
                id: "file-\(payload.connectionId.uuidString)-\(hit.path)",
                item: item,
                isRemoteResult: true
            )
        }

        let items = deduplicatedResultItems(serverItems + fileItems)
        guard !items.isEmpty else { return nil }

        return SearchResultSection(
            id: sourceSectionId(payload.connectionId),
            title: payload.sourceName,
            subtitle: payload.sourceSubtitle,
            items: items
        )
    }

    private func mergedSections(_ sections: [SearchResultSection]) -> [SearchResultSection] {
        var order: [String] = []
        var byId: [String: SearchResultSection] = [:]

        for section in sections {
            if let existing = byId[section.id] {
                let mergedItems = deduplicatedResultItems(existing.items + section.items)
                byId[section.id] = SearchResultSection(
                    id: existing.id,
                    title: existing.title,
                    subtitle: mergedSubtitle(existing.subtitle, section.subtitle),
                    items: mergedItems
                )
            } else {
                order.append(section.id)
                byId[section.id] = section
            }
        }

        return order.compactMap { byId[$0] }
    }

    private func mergedSubtitle(_ lhs: String?, _ rhs: String?) -> String? {
        let parts = [lhs, rhs]
            .compactMap { $0 }
            .flatMap { $0.components(separatedBy: " · ") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var seen: Set<String> = []
        let uniqueParts = parts.filter { seen.insert($0).inserted }
        guard !uniqueParts.isEmpty else { return nil }
        return uniqueParts.joined(separator: " · ")
    }

    private func makeMediaItem(from hit: RemoteFileHit, connectionId: UUID) -> MediaItem {
        let parsed = FileNameParser.parse(hit.name)
        let item = MediaItem(
            title: parsed.title,
            fileURL: hit.streamURL,
            mediaType: parsed.isTV ? .tvEpisode : .movie,
            fileSize: hit.size
        )
        item.year = parsed.year
        item.seasonNumber = parsed.season
        item.episodeNumber = parsed.episode
        item.showTitle = parsed.isTV ? parsed.title : nil
        item.serverId = hit.path
        item.sourceConnectionId = connectionId
        item.originalFileName = hit.name
        let ext = (hit.name as NSString).pathExtension
        item.container = ext.isEmpty ? nil : ext.lowercased()
        return item
    }

    private func deduplicatedResultItems(_ items: [SearchResultItem]) -> [SearchResultItem] {
        var seenStableKeys: Set<String> = []
        var seenMetadataKeys: Set<String> = []
        return items.filter { result in
            let item = result.item
            let stableKey = item.serverId.map { "server:\($0)" } ?? "url:\(item.fileURL.absoluteString)"
            let metadataKey = [
                item.displayTitle.lowercased(),
                item.year.map(String.init) ?? "",
                item.duration > 0 ? String(Int(item.duration)) : "",
            ].joined(separator: "|")
            guard seenStableKeys.insert(stableKey).inserted else { return false }
            guard seenMetadataKeys.insert(metadataKey).inserted else { return false }
            return true
        }
    }
}

private final class MacSearchServiceBox: @unchecked Sendable {
    let service: RemoteFileService

    init(_ service: RemoteFileService) {
        self.service = service
    }
}

private struct MacSearchServiceLease: @unchecked Sendable {
    let service: RemoteFileService
    let isReused: Bool
}

/// 按连接缓存已连上的服务并维护单连接串行租约：
/// - 不同连接并行搜索，单个慢/离线源不会阻塞其他快速源；
/// - 同一连接的非线程安全服务（如 SMBService）严格串行使用，淘汰时等在途租约释放后再断开。
private actor MacSearchServicePool {
    private struct Entry {
        let snapshot: SearchConnectionSnapshot
        let task: Task<MacSearchServiceBox, Error>
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct Slot {
        var entry: Entry?
        var isLeased = false
        var waiters: [Waiter] = []
        var pendingDisconnects: [Entry] = []
    }

    private var slots: [UUID: Slot] = [:]

    func acquireLease(for connectionId: UUID) async throws {
        try Task.checkCancellation()
        if slots[connectionId]?.isLeased != true {
            var slot = slots[connectionId] ?? Slot()
            slot.isLeased = true
            slots[connectionId] = slot
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueueWaiter(id: waiterID, connectionId: connectionId, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID, connectionId: connectionId) }
        }
    }

    func releaseLease(for connectionId: UUID) {
        guard var slot = slots[connectionId] else { return }
        let disconnects = slot.pendingDisconnects
        slot.pendingDisconnects.removeAll()
        for entry in disconnects {
            disconnect(entry)
        }

        if !slot.waiters.isEmpty {
            let next = slot.waiters.removeFirst()
            slot.isLeased = true
            slots[connectionId] = slot
            next.continuation.resume()
            return
        }

        slot.isLeased = false
        if slot.entry == nil {
            slots[connectionId] = nil
        } else {
            slots[connectionId] = slot
        }
    }

    func service(for snapshot: SearchConnectionSnapshot, forceReconnect: Bool) async throws -> MacSearchServiceLease {
        var slot = slots[snapshot.id] ?? Slot()
        let task: Task<MacSearchServiceBox, Error>
        let isReused: Bool
        if let entry = slot.entry, !forceReconnect, entry.snapshot == snapshot {
            task = entry.task
            isReused = true
        } else {
            isReused = false
            if let oldEntry = slot.entry {
                slot.entry = nil
                oldEntry.task.cancel()
                disconnect(oldEntry)
            }
            task = Task {
                try Task.checkCancellation()
                let service = RemoteServiceFactory.create(for: snapshot.type)
                try await service.connect(config: snapshot.config)
                return MacSearchServiceBox(service)
            }
            slot.entry = Entry(snapshot: snapshot, task: task)
            slots[snapshot.id] = slot
        }

        do {
            let box = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            return MacSearchServiceLease(service: box.service, isReused: isReused)
        } catch {
            if slots[snapshot.id]?.entry?.task == task {
                slots[snapshot.id]?.entry = nil
            }
            throw error
        }
    }

    func invalidate(_ connectionId: UUID) {
        guard var slot = slots[connectionId] else { return }
        if let entry = slot.entry {
            slot.entry = nil
            scheduleDisconnect(entry, in: &slot)
        }
        if !slot.isLeased && slot.waiters.isEmpty && slot.pendingDisconnects.isEmpty {
            slots[connectionId] = nil
        } else {
            slots[connectionId] = slot
        }
    }

    func invalidateAll() {
        for connectionId in Array(slots.keys) {
            invalidate(connectionId)
        }
    }

    func retainOnly(_ snapshots: [SearchConnectionSnapshot]) {
        let current = Dictionary(snapshots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for connectionId in Array(slots.keys) {
            guard let entry = slots[connectionId]?.entry, current[connectionId] != entry.snapshot else {
                continue
            }
            invalidate(connectionId)
        }
    }

    private func enqueueWaiter(
        id: UUID,
        connectionId: UUID,
        continuation: CheckedContinuation<Void, Error>
    ) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }
        var slot = slots[connectionId] ?? Slot()
        if !slot.isLeased {
            slot.isLeased = true
            slots[connectionId] = slot
            continuation.resume()
            return
        }
        slot.waiters.append(Waiter(id: id, continuation: continuation))
        slots[connectionId] = slot
    }

    private func cancelWaiter(id: UUID, connectionId: UUID) {
        guard var slot = slots[connectionId],
              let index = slot.waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = slot.waiters.remove(at: index)
        slots[connectionId] = slot
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func scheduleDisconnect(_ entry: Entry, in slot: inout Slot) {
        entry.task.cancel()
        if slot.isLeased {
            slot.pendingDisconnects.append(entry)
        } else {
            disconnect(entry)
        }
    }

    private func disconnect(_ entry: Entry) {
        Task {
            guard let box = try? await entry.task.value else { return }
            await box.service.disconnect()
        }
    }
}

private struct SearchConnectionSnapshot: Sendable, Equatable {
    let id: UUID
    let name: String
    let type: ConnectionType
    let host: String
    let port: Int
    let username: String?
    let password: String?
    let path: String?
    let bookmarkData: Data?

    var config: ConnectionConfig {
        ConnectionConfig(
            connectionId: id,
            type: type,
            host: host,
            port: port,
            username: username,
            password: password,
            path: path,
            bookmarkData: bookmarkData
        )
    }

    var isFileSearchable: Bool {
        switch type {
        case .localFolder, .smb, .webdav, .alist, .fnos:
            return true
        default:
            return false
        }
    }

    var isSearchEligible: Bool {
        type.isMediaServer || isFileSearchable
    }

    init(connection: SavedConnection, password: String?) {
        self.id = connection.id
        self.name = connection.name
        self.type = connection.type
        self.host = connection.host
        self.port = connection.port
        self.username = connection.username
        self.password = password
        self.path = connection.path
        self.bookmarkData = connection.bookmarkData
    }
}

private struct RemoteSearchPayload: Sendable {
    let connectionId: UUID
    let sourceName: String
    let sourceSubtitle: String
    let serverItems: [ServerMediaItem]
    let files: [RemoteFileHit]
}

private struct RemoteFileHit: Sendable {
    let name: String
    let path: String
    let size: Int64
    let streamURL: URL
}
