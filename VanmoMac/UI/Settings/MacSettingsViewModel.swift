import SwiftUI
import Combine
import VanmoCore

enum MacSubtitleStyleKeys {
    static let textColorKey = "subtitle.textColorHex"
    static let backgroundColorKey = "subtitle.backgroundColorHex"
    static let positionKey = "subtitle.position"
}

enum MacSubtitlePosition: String, CaseIterable, Identifiable {
    case top
    case bottom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .top: L10n.tr("顶部")
        case .bottom: L10n.tr("底部")
        }
    }
}

@MainActor
final class MacSettingsViewModel: ObservableObject {
    @AppStorage("playback.autoPlay") var autoPlayNext = true
    @AppStorage("playback.resumePlayback") var resumePlayback = true
    @AppStorage("playback.defaultRate") var defaultRate: Double = 1.0
    @AppStorage(PlaybackPreferences.hardwareDecodingKey) var hardwareDecoding = true
    @AppStorage(PlaybackPreferences.audioOutputModeKey) var audioOutputMode: AudioOutputMode = .auto

    @AppStorage("subtitle.autoLoad") var subtitleAutoLoad = true
    @AppStorage("subtitle.fontSize") var subtitleFontSize: Double = 18
    @AppStorage("subtitle.preferredLanguage") var subtitlePreferredLanguage = "zh"
    @AppStorage(OpenSubtitlesCredentialStore.enabledKey) var openSubtitlesEnabled = false
    @AppStorage(MacSubtitleStyleKeys.textColorKey) var subtitleTextColorHex = "#FFFFFFFF"
    @AppStorage(MacSubtitleStyleKeys.backgroundColorKey) var subtitleBackgroundColorHex = "#00000099"
    @AppStorage(MacSubtitleStyleKeys.positionKey) var subtitlePositionRaw = MacSubtitlePosition.bottom.rawValue
    @AppStorage(MacSubtitleStylePreferences.outlineWeightKey) var subtitleOutlineWeightRaw = MacSubtitleOutlineWeight.medium.rawValue

    @AppStorage("library.autoScan") var libraryAutoScan = true
    @AppStorage("metadata.autoDownload") var metadataAutoDownload = true
    @AppStorage(MacAppearanceMode.storageKey) var appearanceMode: MacAppearanceMode = .system
    @AppStorage(AppLanguagePreference.storageKey) var languagePreference: AppLanguagePreference = .chinese

    @AppStorage(CloudSyncPreferences.enabledKey) var cloudSyncEnabled = true
    @Published var cloudSyncStatusMessage: String?

    @Published var cacheSize: String = L10n.tr("计算中...")
    @Published var metadataCacheSize: String = L10n.tr("计算中...")
    @Published var showClearCacheAlert = false
    @Published var showClearMetadataCacheAlert = false
    @Published var showClearOpenSubtitlesAlert = false
    @Published var showResetAlert = false
    @Published var openSubtitlesAPIKey = ""
    @Published var openSubtitlesUsername = ""
    @Published var openSubtitlesPassword = ""
    @Published var openSubtitlesStatusMessage: String?
    @Published var isTestingOpenSubtitles = false
    @Published var fanartPersonalAPIKey = ""
    @Published var fanartStatusMessage: String?
    @Published private(set) var hasSavedFanartPersonalAPIKey = false

    init() {
        openSubtitlesAPIKey = OpenSubtitlesCredentialStore.apiKey ?? ""
        openSubtitlesUsername = OpenSubtitlesCredentialStore.username ?? ""
        openSubtitlesPassword = OpenSubtitlesCredentialStore.password ?? ""
        let savedFanartKey = FanartCredentialStore.personalAPIKey
        fanartPersonalAPIKey = savedFanartKey ?? ""
        hasSavedFanartPersonalAPIKey = savedFanartKey != nil
    }

    var subtitleTextColor: Color {
        get { Color(rgbaHex: subtitleTextColorHex) ?? .white }
        set { subtitleTextColorHex = newValue.rgbaHex }
    }

    var subtitleBackgroundColor: Color {
        get { Color(rgbaHex: subtitleBackgroundColorHex) ?? Color.black.opacity(0.6) }
        set { subtitleBackgroundColorHex = newValue.rgbaHex }
    }

    var subtitleBackgroundOpacity: Double {
        get {
            let comps = NSColor(subtitleBackgroundColor).usingColorSpace(.sRGB)?.cgColor.components
            return Double(comps?.count == 4 ? comps?[3] ?? 0.6 : 0.6)
        }
        set {
            let clamped = min(max(newValue, 0), 1)
            let base = NSColor(subtitleBackgroundColor).usingColorSpace(.sRGB) ?? NSColor.black
            let updated = NSColor(
                srgbRed: base.redComponent,
                green: base.greenComponent,
                blue: base.blueComponent,
                alpha: clamped
            )
            subtitleBackgroundColor = Color(nsColor: updated)
        }
    }

    var subtitlePosition: MacSubtitlePosition {
        get { MacSubtitlePosition(rawValue: subtitlePositionRaw) ?? .bottom }
        set { subtitlePositionRaw = newValue.rawValue }
    }

    var subtitleOutlineWeight: MacSubtitleOutlineWeight {
        get { MacSubtitleOutlineWeight(rawValue: subtitleOutlineWeightRaw) ?? .medium }
        set { subtitleOutlineWeightRaw = newValue.rawValue }
    }

    var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    var cloudSyncLastUpdatedText: String {
        guard let lastSyncAt = CloudSyncPreferences.lastSyncAt else {
            return L10n.tr("尚未同步")
        }
        let formatter = RelativeDateTimeFormatter()
        return LocalizedFormat.relativeDate(lastSyncAt)
    }

    func bindCloudSyncCoordinator(_ coordinator: CloudSyncCoordinator) {
        cloudSyncStatusMessage = coordinator.statusMessage
    }

    func updateCloudSyncEnabled(_ enabled: Bool, coordinator: CloudSyncCoordinator) {
        guard CloudSyncAvailability.isCloudKitEnabled else { return }
        cloudSyncEnabled = enabled
        coordinator.setEnabled(enabled)
        cloudSyncStatusMessage = coordinator.statusMessage
    }

    func calculateCacheSize() async {
        let cachePath = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        guard let cachePath else {
            cacheSize = L10n.tr("未知")
            return
        }

        let totalSize = await Task.detached(priority: .utility) {
            Self.directorySize(at: cachePath)
        }.value

        cacheSize = totalSize.map(\.formattedFileSize) ?? L10n.tr("未知")
    }

    func calculateMetadataCacheSize() async {
        let size = (try? await MetadataCache.shared.diskSize()) ?? 0
        metadataCacheSize = size.formattedFileSize
    }

    func clearMetadataCache() async {
        try? await MetadataCache.shared.deleteAll()
        await calculateMetadataCacheSize()
    }

    func clearCache() async {
        let cachePath = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        guard let cachePath else { return }

        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: cachePath)
            try? FileManager.default.createDirectory(at: cachePath, withIntermediateDirectories: true)
        }.value

        await calculateCacheSize()
    }

    @discardableResult
    func saveOpenSubtitlesCredentials() -> Bool {
        do {
            try OpenSubtitlesCredentialStore.saveCredentials(
                apiKey: openSubtitlesAPIKey.trimmingCharacters(in: .whitespacesAndNewlines),
                username: openSubtitlesUsername.trimmingCharacters(in: .whitespacesAndNewlines),
                password: openSubtitlesPassword
            )
            openSubtitlesStatusMessage = L10n.tr("OpenSubtitles 配置已保存")
            return true
        } catch {
            openSubtitlesStatusMessage = error.localizedDescription
            return false
        }
    }

    func testOpenSubtitlesLogin() async {
        guard !isTestingOpenSubtitles else { return }
        let trimmedAPIKey = openSubtitlesAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUsername = openSubtitlesUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasFormInput = !trimmedAPIKey.isEmpty || !trimmedUsername.isEmpty || !openSubtitlesPassword.isEmpty
        if hasFormInput {
            guard saveOpenSubtitlesCredentials() else { return }
        }
        isTestingOpenSubtitles = true
        defer { isTestingOpenSubtitles = false }

        do {
            let response = try await OpenSubtitlesProvider.testLogin()
            let quota = response.user.allowedDownloads.map { L10n.tr("，下载额度 %d", $0) } ?? ""
            openSubtitlesStatusMessage = L10n.tr("登录成功：%@%@", response.user.level ?? "OpenSubtitles", quota)
        } catch {
            openSubtitlesStatusMessage = error.localizedDescription
        }
    }

    func clearOpenSubtitlesCredentials(showStatusMessage: Bool = true) {
        OpenSubtitlesCredentialStore.clearAll()
        openSubtitlesEnabled = false
        openSubtitlesAPIKey = ""
        openSubtitlesUsername = ""
        openSubtitlesPassword = ""
        openSubtitlesStatusMessage = showStatusMessage ? L10n.tr("OpenSubtitles 配置已清除") : nil
    }

    func saveFanartPersonalAPIKey() {
        do {
            try FanartCredentialStore.savePersonalAPIKey(fanartPersonalAPIKey)
            let trimmed = fanartPersonalAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            fanartPersonalAPIKey = trimmed
            hasSavedFanartPersonalAPIKey = !trimmed.isEmpty
            fanartStatusMessage = trimmed.isEmpty
                ? L10n.tr("Fanart.tv Personal Key 已清除")
                : L10n.tr("Fanart.tv Personal Key 已保存")
        } catch {
            fanartStatusMessage = error.localizedDescription
        }
    }

    func clearFanartPersonalAPIKey(showStatusMessage: Bool = true) {
        do {
            try FanartCredentialStore.clearPersonalAPIKey()
            fanartPersonalAPIKey = ""
            hasSavedFanartPersonalAPIKey = false
            fanartStatusMessage = showStatusMessage ? L10n.tr("Fanart.tv Personal Key 已清除") : nil
        } catch {
            fanartStatusMessage = error.localizedDescription
        }
    }

    func resetAllSettings() {
        autoPlayNext = true
        resumePlayback = true
        defaultRate = 1.0
        hardwareDecoding = true
        audioOutputMode = .auto
        subtitleAutoLoad = true
        subtitleFontSize = 18
        subtitlePreferredLanguage = "zh"
        clearOpenSubtitlesCredentials(showStatusMessage: false)
        subtitleTextColorHex = "#FFFFFFFF"
        subtitleBackgroundColorHex = "#00000099"
        subtitlePositionRaw = MacSubtitlePosition.bottom.rawValue
        subtitleOutlineWeightRaw = MacSubtitleOutlineWeight.medium.rawValue
        libraryAutoScan = true
        metadataAutoDownload = true
        appearanceMode = .system
        languagePreference = .chinese
        cloudSyncEnabled = true
        CloudSyncPreferences.isEnabled = true
    }

    private nonisolated static func directorySize(at url: URL) -> Int64? {
        let resourceKeys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(resourceKeys),
            options: .skipsHiddenFiles
        ) else {
            return nil
        }

        var totalSize: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let attrs = try? fileURL.resourceValues(forKeys: resourceKeys),
                  attrs.isRegularFile == true else { continue }
            totalSize += Int64(attrs.totalFileAllocatedSize ?? 0)
        }
        return totalSize
    }
}
