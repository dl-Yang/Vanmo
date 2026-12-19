import CoreText
import Foundation
import VanmoCore
import VPlayerTypes

enum VPlayerSubtitleMapper {
    static func map(_ events: [SubtitleEvent]) -> SubtitleContent? {
        guard !events.isEmpty else { return nil }

        let validEvents = events.filter { event in
            switch event.content {
            case .bitmap:
                return true
            case .text(let subtitleText):
                return !subtitleText.plainText.trimmingCharacters(in: .newlines).isEmpty
            @unknown default:
                return false
            }
        }

        guard !validEvents.isEmpty else { return nil }
        return SubtitleContent(vplayerEvents: validEvents)
    }
}

enum VPlayerSubtitleErrorMessage {
    static func localizedDescription(for error: Error) -> String {
        guard let vError = error as? VPlayerError else {
            return error.localizedDescription
        }
        switch vError {
        case .subtitleParseFailed(let reason):
            return localizedParseReason(reason)
        default:
            return error.localizedDescription
        }
    }

    private static func localizedParseReason(_ reason: String) -> String {
        let lower = reason.lowercased()
        if lower.contains("exceeds") && lower.contains("bytes") {
            return L10n.tr("字幕文件体积超出限制，无法加载")
        }
        if lower.contains("event limit") && lower.contains("exceeded") {
            return L10n.tr("字幕条目数量超出上限，无法加载")
        }
        if lower.contains("empty subtitle file") {
            return L10n.tr("字幕文件为空")
        }
        if lower.hasPrefix("cannot read ") {
            return L10n.tr("无法读取字幕文件")
        }
        if lower.contains("cannot decode text") {
            return L10n.tr("无法识别字幕文件编码")
        }
        if lower.contains("unrecognized subtitle format") {
            return L10n.tr("不支持的字幕格式")
        }
        if lower.contains("no valid subtitle cue") {
            return L10n.tr("未解析到有效的字幕内容")
        }
        return reason
    }
}

/// 进程内按需注册内嵌字幕字体（数据由 VPlayer 提供，宿主负责注册，避免重复注册报错）。
final class SubtitleFontRegistry: @unchecked Sendable {
    static let shared = SubtitleFontRegistry()

    private struct FontKey: Hashable {
        let name: String
        let data: Data
    }

    private let lock = NSLock()
    private var registeredKeys: Set<FontKey> = []

    func register(_ fonts: [SubtitleFontResource]) {
        for font in fonts {
            let key = FontKey(name: font.name, data: font.data)
            lock.lock()
            let inserted = registeredKeys.insert(key).inserted
            lock.unlock()
            guard inserted else { continue }
            guard let provider = CGDataProvider(data: font.data as CFData),
                  let cgFont = CGFont(provider) else { continue }
            var error: Unmanaged<CFError>?
            _ = CTFontManagerRegisterGraphicsFont(cgFont, &error)
        }
    }
}
