import Foundation
import SwiftData

/// 统一管理本地与游离 `MediaItem` 的播放进度解析、防零覆盖保护与持久化。
/// 解决首页缓存 / 文件夹列表 / 剧集列表传入 `modelContext == nil` 临时对象时
/// 进度无法写回本地库、或加载未完成关闭时将历史进度覆盖为 0 的问题。
@MainActor
public enum PlaybackProgressPersistence {
    public static func effectiveStartPosition(
        position: TimeInterval,
        duration: TimeInterval,
        isWatched: Bool
    ) -> TimeInterval {
        guard position.isFinite, position > 0.1 else { return 0 }
        if duration > 30, isWatched, position >= duration - 10 {
            return 0
        }
        if duration > 5 {
            return min(position, max(0, duration - 2))
        }
        return position
    }

    public static func resolveStartPosition(
        for item: MediaItem,
        explicitStart: TimeInterval = 0,
        in context: ModelContext?,
        resumeEnabled: Bool = PlaybackPreferences.resumePlaybackEnabled
    ) -> TimeInterval {
        guard resumeEnabled, !item.isLiveStream else { return 0 }

        var candidatePosition = explicitStart > 0 ? explicitStart : item.lastPlaybackPosition
        var candidateDuration = item.duration
        var candidateWatched = item.isWatched

        if let context, let stored = findStoredItem(for: item, in: context), stored !== item {
            if candidateDuration <= 0, stored.duration > 0 {
                candidateDuration = stored.duration
            }
            if stored.isWatched {
                candidateWatched = true
            }
            if item.subtitlePreference == nil, let pref = stored.subtitlePreference {
                item.subtitlePreference = pref
            }
            if explicitStart <= 0 {
                let storedDate = stored.lastPlayedAt ?? .distantPast
                let itemDate = item.lastPlayedAt ?? .distantPast
                if stored.lastPlaybackPosition > 0 &&
                    (candidatePosition <= 0 || storedDate > itemDate || item.modelContext == nil && stored.lastPlaybackPosition >= candidatePosition) {
                    candidatePosition = stored.lastPlaybackPosition
                    item.lastPlaybackPosition = stored.lastPlaybackPosition
                    item.lastPlayedAt = stored.lastPlayedAt
                }
            }
        }

        return effectiveStartPosition(
            position: candidatePosition,
            duration: candidateDuration,
            isWatched: candidateWatched
        )
    }

    public static func syncState(for item: MediaItem, in context: ModelContext) {
        guard let stored = findStoredItem(for: item, in: context), stored !== item else { return }
        applyState(from: stored, to: item)
    }

    /// 批量同步游离预览对象的播放/收藏状态：按 `sourceConnectionId` 一次性查库建索引，
    /// 避免循环调用 `syncState(for:in:)` 引发 N+1 同步 SwiftData 查询。
    public static func syncStates(for items: [MediaItem], in context: ModelContext) {
        let detachedItems = items.filter { !$0.isDeleted && $0.modelContext !== context }
        guard !detachedItems.isEmpty else { return }

        let grouped = Dictionary(grouping: detachedItems, by: \.sourceConnectionId)
        for (sourceConnectionId, group) in grouped {
            let descriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate<MediaItem> { candidate in
                    candidate.sourceConnectionId == sourceConnectionId
                }
            )
            guard let candidates = try? context.fetch(descriptor), !candidates.isEmpty else { continue }

            var byServerId: [String: MediaItem] = [:]
            var byURL: [String: MediaItem] = [:]
            byServerId.reserveCapacity(candidates.count)
            byURL.reserveCapacity(candidates.count)

            for candidate in candidates where !candidate.isDeleted {
                if let serverId = candidate.serverId, !serverId.isEmpty {
                    if let existing = byServerId[serverId] {
                        if isOlder(existing, candidate) {
                            byServerId[serverId] = candidate
                        }
                    } else {
                        byServerId[serverId] = candidate
                    }
                }
            }

            let needsURLLookup = group.contains { item in
                guard let serverId = item.serverId, !serverId.isEmpty else { return true }
                return byServerId[serverId] == nil
            }
            if needsURLLookup {
                for candidate in candidates where !candidate.isDeleted {
                    let urlKey = candidate.fileURL.standardizedFileURL.absoluteString
                    if let existing = byURL[urlKey] {
                        if isOlder(existing, candidate) {
                            byURL[urlKey] = candidate
                        }
                    } else {
                        byURL[urlKey] = candidate
                    }
                }
            }

            for item in group {
                let stored: MediaItem?
                if let serverId = item.serverId, !serverId.isEmpty, let match = byServerId[serverId] {
                    stored = match
                } else {
                    stored = byURL[item.fileURL.standardizedFileURL.absoluteString]
                }
                if let stored, stored !== item {
                    applyState(from: stored, to: item)
                }
            }
        }
    }

    private static func applyState(from stored: MediaItem, to item: MediaItem) {
        item.isWatched = stored.isWatched
        item.lastPlaybackPosition = stored.lastPlaybackPosition
        item.lastPlayedAt = stored.lastPlayedAt
        item.isFavorite = stored.isFavorite
        if item.subtitlePreference == nil {
            item.subtitlePreference = stored.subtitlePreference
        }
        if item.duration <= 0, stored.duration > 0 {
            item.duration = stored.duration
        }
    }

    public struct PersistResult {
        public let item: MediaItem
        public let context: ModelContext
    }

    @discardableResult
    public static func persistProgress(
        for item: MediaItem,
        position: TimeInterval,
        duration: TimeInterval,
        hasPreparedPlayback: Bool,
        in context: ModelContext?,
        onMarkedWatched: (() -> Void)? = nil
    ) -> PersistResult? {
        guard !item.isLiveStream, !item.isDeleted, hasPreparedPlayback else {
            return nil
        }

        let safePosition = (position.isFinite && position >= 0) ? position : 0
        let safeDuration = (duration.isFinite && duration > 0) ? duration : item.duration
        let clampedPosition = safeDuration > 0 ? min(safePosition, safeDuration) : safePosition
        let now = Date()
        let isFinished = safeDuration > 0 && (clampedPosition / safeDuration) > 0.9

        item.lastPlaybackPosition = clampedPosition
        item.lastPlayedAt = now
        if item.duration <= 0, safeDuration > 0 {
            item.duration = safeDuration
        }
        if isFinished {
            item.isWatched = true
            onMarkedWatched?()
        }

        let targetContext = item.modelContext ?? context
        guard let targetContext else { return nil }

        let targetItem: MediaItem
        if item.modelContext != nil {
            targetItem = item
        } else if let existing = findStoredItem(for: item, in: targetContext) {
            existing.lastPlaybackPosition = clampedPosition
            existing.lastPlayedAt = now
            if existing.duration <= 0, safeDuration > 0 {
                existing.duration = safeDuration
            }
            if isFinished {
                existing.isWatched = true
            }
            if let pref = item.subtitlePreference {
                existing.subtitlePreference = pref
            }
            targetItem = existing
        } else {
            guard clampedPosition > 0.5 || item.isWatched else { return nil }
            if let connectionId = item.sourceConnectionId,
               let connection = fetchConnection(id: connectionId, in: targetContext),
               connection.type.isMediaServer {
                item.isProgressCloudSynced = false
                item.isFavoriteCloudSynced = false
            }
            targetContext.insert(item)
            targetItem = item
        }

        try? targetContext.save()
        return PersistResult(item: targetItem, context: targetContext)
    }

    public static func persistSubtitlePreference(
        _ preference: String,
        for item: MediaItem,
        in context: ModelContext?
    ) {
        item.subtitlePreference = preference
        let targetContext = item.modelContext ?? context
        guard let targetContext else { return }

        if item.modelContext != nil {
            try? targetContext.save()
            return
        }
        if let existing = findStoredItem(for: item, in: targetContext) {
            existing.subtitlePreference = preference
            try? targetContext.save()
        }
    }

    public static func findStoredItem(for item: MediaItem, in context: ModelContext) -> MediaItem? {
        if item.modelContext === context {
            return item
        }

        let sourceConnectionId = item.sourceConnectionId
        if let serverId = item.serverId, !serverId.isEmpty {
            let descriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate<MediaItem> { candidate in
                    candidate.sourceConnectionId == sourceConnectionId &&
                        candidate.serverId == serverId
                }
            )
            if let matches = try? context.fetch(descriptor), !matches.isEmpty {
                return matches.max(by: isOlder)
            }
        }

        let targetURL = item.fileURL.standardizedFileURL.absoluteString
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { candidate in
                candidate.sourceConnectionId == sourceConnectionId
            }
        )
        guard let candidates = try? context.fetch(descriptor) else { return nil }
        let urlMatches = candidates.filter {
            $0.fileURL.standardizedFileURL.absoluteString == targetURL
        }
        return urlMatches.max(by: isOlder)
    }

    private static func fetchConnection(id: UUID, in context: ModelContext) -> SavedConnection? {
        let descriptor = FetchDescriptor<SavedConnection>(
            predicate: #Predicate<SavedConnection> { $0.id == id }
        )
        return try? context.fetch(descriptor).first
    }

    private static func isOlder(_ lhs: MediaItem, _ rhs: MediaItem) -> Bool {
        let lhsDate = lhs.lastPlayedAt ?? .distantPast
        let rhsDate = rhs.lastPlayedAt ?? .distantPast
        if lhsDate != rhsDate {
            return lhsDate < rhsDate
        }
        return lhs.lastPlaybackPosition < rhs.lastPlaybackPosition
    }
}
