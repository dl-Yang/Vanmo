import SwiftUI
import Combine
import VanmoCore

@MainActor
final class SettingsViewModel: ObservableObject {
    @AppStorage("playback.autoPlay") var autoPlayNext = true
    @AppStorage("playback.resumePlayback") var resumePlayback = true
    @AppStorage("playback.defaultRate") var defaultRate: Double = 1.0
    @AppStorage(PlaybackPreferences.hardwareDecodingKey) var hardwareDecoding = true
    @AppStorage(PlaybackPreferences.audioOutputModeKey) var audioOutputMode: AudioOutputMode = .auto

    @AppStorage("subtitle.autoLoad") var subtitleAutoLoad = true
    @AppStorage("subtitle.fontSize") var subtitleFontSize: Double = 18
    @AppStorage("subtitle.preferredLanguage") var subtitlePreferredLanguage = "zh"
    @AppStorage(OpenSubtitlesCredentialStore.enabledKey) var openSubtitlesEnabled = false
    @AppStorage(SubtitleStylePreferences.textColorKey) var subtitleTextColorHex = "#FFFFFFFF"
    @AppStorage(SubtitleStylePreferences.backgroundColorKey) var subtitleBackgroundColorHex = "#00000099"
    @AppStorage(SubtitleStylePreferences.positionKey) var subtitlePositionRaw = SubtitleStyle.SubtitlePosition.bottom.rawValue
    @AppStorage(SubtitleStylePreferences.outlineWeightKey) var subtitleOutlineRaw = SubtitleStyle.SubtitleOutlineWeight.medium.rawValue

    private var cacheSizeGeneration = 0

    var subtitleTextColor: Color {
        get { Color(rgbaHex: subtitleTextColorHex) ?? .white }
        set { subtitleTextColorHex = newValue.rgbaHex }
    }

    var subtitleBackgroundColor: Color {
        get { Color(rgbaHex: subtitleBackgroundColorHex) ?? Color.black.opacity(0.6) }
        set { subtitleBackgroundColorHex = newValue.rgbaHex }
    }

    var subtitleOutlineWeight: SubtitleStyle.SubtitleOutlineWeight {
        get { SubtitleStyle.SubtitleOutlineWeight(rawValue: subtitleOutlineRaw) ?? .medium }
        set { subtitleOutlineRaw = newValue.rawValue }
    }

    var subtitleBackgroundOpacity: Double {
        get {
            let trimmed = subtitleBackgroundColorHex.trimmingCharacters(in: .whitespacesAndNewlines)
            let raw = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
            guard raw.count == 8, let alphaByte = UInt64(raw.suffix(2), radix: 16) else {
                return 0.6
            }
            return Double(alphaByte) / 255.0
        }
        set {
            let clamped = min(max(newValue, 0), 1)
            let alphaByte = Int((clamped * 255).rounded())
            let trimmed = subtitleBackgroundColorHex.trimmingCharacters(in: .whitespacesAndNewlines)
            let raw = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
            let rgbPrefix = raw.count >= 6 ? String(raw.prefix(6)) : "000000"
            subtitleBackgroundColorHex = String(format: "#%@%02X", rgbPrefix, alphaByte)
        }
    }

    @AppStorage("library.autoScan") var libraryAutoScan = true
    @AppStorage("library.showUnwatched") var showUnwatchedBadge = true
    @AppStorage("metadata.autoDownload") var metadataAutoDownload = true

    @AppStorage(ColorTheme.storageKey) var theme: ColorTheme = .system
    @AppStorage(AppLanguagePreference.storageKey) var languagePreference: AppLanguagePreference = .chinese

    @AppStorage(CloudSyncPreferences.enabledKey) var cloudSyncEnabled = true
    @Published var cloudSyncStatusMessage: String?

    @Published var cacheSize: String = L10n.tr("计算中...")
    @Published var metadataCacheSize: String = L10n.tr("计算中...")
    @Published var showClearCacheAlert = false
    @Published var showClearMetadataCacheAlert = false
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
        cacheSizeGeneration += 1
        let generation = cacheSizeGeneration
        let cachePath = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        guard let cachePath else {
            cacheSize = L10n.tr("未知")
            return
        }

        let totalSize: Int64? = await Task.detached(priority: .utility) {
            let resourceKeys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
            guard let enumerator = FileManager.default.enumerator(
                at: cachePath,
                includingPropertiesForKeys: Array(resourceKeys),
                options: .skipsHiddenFiles
            ) else {
                return nil
            }

            var size: Int64 = 0
            for case let fileURL as URL in enumerator {
                if Task.isCancelled { return nil }
                guard let attrs = try? fileURL.resourceValues(forKeys: resourceKeys),
                      attrs.isRegularFile == true else { continue }
                size += Int64(attrs.totalFileAllocatedSize ?? 0)
            }
            return size
        }.value

        guard !Task.isCancelled, generation == cacheSizeGeneration else { return }
        cacheSize = totalSize?.formattedFileSize ?? L10n.tr("未知")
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

        try? FileManager.default.removeItem(at: cachePath)
        try? FileManager.default.createDirectory(at: cachePath, withIntermediateDirectories: true)

        await calculateCacheSize()
    }

    func saveOpenSubtitlesCredentials() {
        do {
            try OpenSubtitlesCredentialStore.saveCredentials(
                apiKey: openSubtitlesAPIKey.trimmingCharacters(in: .whitespacesAndNewlines),
                username: openSubtitlesUsername.trimmingCharacters(in: .whitespacesAndNewlines),
                password: openSubtitlesPassword
            )
            openSubtitlesStatusMessage = L10n.tr("OpenSubtitles 配置已保存")
        } catch {
            openSubtitlesStatusMessage = error.localizedDescription
        }
    }

    func testOpenSubtitlesLogin() async {
        guard !isTestingOpenSubtitles else { return }
        saveOpenSubtitlesCredentials()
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

    func clearOpenSubtitlesCredentials() {
        OpenSubtitlesCredentialStore.clearAll()
        openSubtitlesEnabled = false
        openSubtitlesAPIKey = ""
        openSubtitlesUsername = ""
        openSubtitlesPassword = ""
        openSubtitlesStatusMessage = L10n.tr("OpenSubtitles 配置已清除")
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

    func clearFanartPersonalAPIKey() {
        do {
            try FanartCredentialStore.clearPersonalAPIKey()
            fanartPersonalAPIKey = ""
            hasSavedFanartPersonalAPIKey = false
            fanartStatusMessage = L10n.tr("Fanart.tv Personal Key 已清除")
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
        openSubtitlesEnabled = false
        clearOpenSubtitlesCredentials()
        subtitleTextColorHex = "#FFFFFFFF"
        subtitleBackgroundColorHex = "#00000099"
        subtitlePositionRaw = SubtitleStyle.SubtitlePosition.bottom.rawValue
        subtitleOutlineRaw = SubtitleStyle.SubtitleOutlineWeight.medium.rawValue
        libraryAutoScan = true
        showUnwatchedBadge = true
        metadataAutoDownload = true
        theme = .system
        languagePreference = .chinese
        cloudSyncEnabled = true
        CloudSyncPreferences.isEnabled = true
    }
}
