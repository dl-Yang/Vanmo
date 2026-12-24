import Foundation

/// Shared header provider for Google Drive Bearer and Baidu Netdisk User-Agent.
public enum StreamingRequestHeaders {
    public static func provider(
        for type: ConnectionType,
        connectionId: UUID
    ) -> (@Sendable () async -> [String: String])? {
        guard type.requiresStreamingHeaderProvider else { return nil }
        switch type {
        case .googleDrive:
            return {
                guard let token = try? await OAuthCoordinator.shared.validAccessToken(
                    for: .googleDrive,
                    connectionId: connectionId
                ) else {
                    return [:]
                }
                return ["Authorization": "Bearer \(token)"]
            }
        case .baiduNetdisk:
            return {
                ["User-Agent": BaiduNetdiskService.requiredUserAgent]
            }
        default:
            return nil
        }
    }

    public static func extractUserAgent(
        from headers: [String: String]
    ) -> (userAgent: String?, headers: [String: String]) {
        var userAgent: String?
        var remaining: [String: String] = [:]
        remaining.reserveCapacity(headers.count)
        for (name, value) in headers {
            if name.caseInsensitiveCompare("User-Agent") == .orderedSame {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    userAgent = trimmed
                }
            } else {
                remaining[name] = value
            }
        }
        return (userAgent, remaining)
    }
}
