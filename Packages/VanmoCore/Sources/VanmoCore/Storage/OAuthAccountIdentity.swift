import Foundation

/// Stable, non-secret account id for an OAuth drive.
/// Tokens stay in the Keychain. A failed lookup returns nil so login can still save the row.
public enum OAuthAccountIdentity {
    public static func accountKey(
        type: ConnectionType,
        providerUserID: String,
        apiHost: String?
    ) -> String? {
        let userID = providerUserID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userID.isEmpty else { return nil }
        guard type == .pCloudDrive else { return userID }
        let host = normalizedAPIHost(apiHost) ?? "api.pcloud.com"
        return "\(userID)|\(host)"
    }

    public static func providerUserID(type: ConnectionType, data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        switch type {
        case .googleDrive:
            return stringValue((object["user"] as? [String: Any])?["permissionId"])
        case .oneDrive, .box:
            return stringValue(object["id"])
        case .pCloudDrive:
            if let result = intValue(object["result"]), result != 0 { return nil }
            return stringValue(object["userid"])
        case .yandexDisk:
            return stringValue((object["user"] as? [String: Any])?["uid"])
        case .baiduNetdisk:
            if let errno = intValue(object["errno"]), errno != 0 { return nil }
            return stringValue(object["uk"])
        default:
            return nil
        }
    }

    public static func fetchAccountKey(
        type: ConnectionType,
        credential: OAuthCredential,
        session: URLSession = .shared
    ) async -> String? {
        guard type.supportsOAuthLogin,
              let request = makeRequest(type: type, credential: credential) else {
            return nil
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            guard let userID = providerUserID(type: type, data: data) else { return nil }
            return accountKey(type: type, providerUserID: userID, apiHost: credential.apiHost)
        } catch {
            return nil
        }
    }

    private static func makeRequest(type: ConnectionType, credential: OAuthCredential) -> URLRequest? {
        let token = credential.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        guard let url = endpoint(type: type, token: token, apiHost: credential.apiHost) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch type {
        case .yandexDisk:
            request.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        case .pCloudDrive, .baiduNetdisk:
            break
        default:
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if type == .baiduNetdisk {
            request.setValue("pan.baidu.com", forHTTPHeaderField: "User-Agent")
        }
        return request
    }

    private static func endpoint(type: ConnectionType, token: String, apiHost: String?) -> URL? {
        switch type {
        case .googleDrive:
            return url(
                "https://www.googleapis.com/drive/v3/about",
                items: [URLQueryItem(name: "fields", value: "user(permissionId)")]
            )
        case .oneDrive:
            return url(
                "https://graph.microsoft.com/v1.0/me/drive",
                items: [URLQueryItem(name: "$select", value: "id")]
            )
        case .box:
            return url(
                "https://api.box.com/2.0/users/me",
                items: [URLQueryItem(name: "fields", value: "id")]
            )
        case .pCloudDrive:
            let host = normalizedAPIHost(apiHost) ?? "api.pcloud.com"
            return url(
                "https://\(host)/userinfo",
                items: [URLQueryItem(name: "access_token", value: token)]
            )
        case .yandexDisk:
            return URL(string: "https://cloud-api.yandex.net/v1/disk")
        case .baiduNetdisk:
            return url(
                "https://pan.baidu.com/rest/2.0/xpan/nas",
                items: [
                    URLQueryItem(name: "method", value: "uinfo"),
                    URLQueryItem(name: "access_token", value: token),
                ]
            )
        default:
            return nil
        }
    }

    private static func url(_ string: String, items: [URLQueryItem]) -> URL? {
        guard var components = URLComponents(string: string) else { return nil }
        components.queryItems = items
        return components.url
    }

    private static func normalizedAPIHost(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let host = ConnectionIdentity.normalizeHost(raw)
        return host.isEmpty ? nil : host
    }

    private static func stringValue(_ value: Any?) -> String? {
        let raw: String?
        switch value {
        case let string as String:
            raw = string
        case let number as NSNumber:
            raw = number.stringValue
        default:
            raw = nil
        }
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let string as String:
            return Int(string)
        default:
            return nil
        }
    }
}
