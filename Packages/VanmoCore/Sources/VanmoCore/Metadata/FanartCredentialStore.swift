import Foundation

public enum FanartCredentialStore {
    public static let personalKeyHelpURL = URL(string: "https://fanart.tv/get-an-api-key/#personal")!
    public static let credentialsInfoKey = "VanmoFanartCredentials"
    public static let projectAPIKeyInfoEntry = "ProjectAPIKey"
    public static let personalAPIKeyAccount = "fanart.personalAPIKey"

    public static var bundledCredentials: [String: Any] {
        Bundle.main.object(forInfoDictionaryKey: credentialsInfoKey) as? [String: Any] ?? [:]
    }

    public static var projectAPIKey: String? {
        resolveProjectAPIKey(in: bundledCredentials)
    }

    public static var personalAPIKey: String? {
        guard let raw = try? KeychainManager.shared.loadString(for: personalAPIKeyAccount) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static var hasAnyAPIKey: Bool {
        projectAPIKey != nil || personalAPIKey != nil
    }

    public static func resolveProjectAPIKey(in credentials: [String: Any]) -> String? {
        let raw = (credentials[projectAPIKeyInfoEntry] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty || raw.hasPrefix("$(") {
            return nil
        }
        return raw
    }

    public static func savePersonalAPIKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try clearPersonalAPIKey()
            return
        }
        try KeychainManager.shared.save(trimmed, for: personalAPIKeyAccount)
    }

    public static func clearPersonalAPIKey() throws {
        try KeychainManager.shared.delete(for: personalAPIKeyAccount)
    }
}
