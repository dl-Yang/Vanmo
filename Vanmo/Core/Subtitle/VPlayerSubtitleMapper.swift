import CoreText
import Foundation
import UIKit
import VanmoCore
import VPlayerTypes

enum VPlayerSubtitleMapper {
    static func map(_ events: [SubtitleEvent]) -> SubtitleContent? {
        guard !events.isEmpty else { return nil }

        var bitmapImage: UIImage?
        var primaryPlacement: SubtitlePlacement?
        let combined = NSMutableAttributedString()
        var plainLines: [String] = []
        var hasStyledRuns = false

        for event in events {
            switch event.content {
            case .bitmap(let bitmap):
                if bitmapImage == nil {
                    bitmapImage = UIImage(cgImage: bitmap.image)
                }
                if primaryPlacement == nil {
                    primaryPlacement = placement(from: bitmap)
                }
            case .text(let subtitleText):
                let trimmed = subtitleText.plainText.trimmingCharacters(in: .newlines)
                guard !trimmed.isEmpty else { continue }
                if !plainLines.isEmpty {
                    combined.append(NSAttributedString(string: "\n"))
                }
                plainLines.append(trimmed)

                if subtitleText.hasExplicitPlacement, primaryPlacement == nil {
                    primaryPlacement = placement(from: subtitleText.placement, canvas: subtitleText.canvas)
                }

                if subtitleText.runs.isEmpty {
                    combined.append(NSAttributedString(string: trimmed))
                } else {
                    for run in subtitleText.runs {
                        let styled = attributedRun(run, canvas: subtitleText.canvas)
                        if run.style.bold || run.style.italic || run.style.underline || run.style.strikeOut
                            || subtitleText.hasExplicitPlacement {
                            hasStyledRuns = true
                        }
                        combined.append(styled)
                    }
                }
            @unknown default:
                continue
            }
        }

        let plain = plainLines.joined(separator: "\n")
        if plain.isEmpty && bitmapImage == nil {
            return nil
        }

        return SubtitleContent(
            text: plain.isEmpty ? nil : plain,
            attributedText: (hasStyledRuns || primaryPlacement != nil) && combined.length > 0 ? combined : nil,
            image: bitmapImage,
            placement: primaryPlacement
        )
    }

    private static func attributedRun(_ run: SubtitleTextRun, canvas: SubtitleCanvas) -> NSAttributedString {
        let style = run.style
        let scaleFactor = canvas.height > 0 ? max(0.5, min(2.0, 288.0 / Double(canvas.height))) : 1.0
        let fontSize = max(12, CGFloat(style.fontSize * scaleFactor))
        var font = UIFont(name: style.fontName, size: fontSize) ?? UIFont.systemFont(ofSize: fontSize, weight: .medium)

        var traits: UIFontDescriptor.SymbolicTraits = []
        if style.bold { traits.insert(.traitBold) }
        if style.italic { traits.insert(.traitItalic) }
        if !traits.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
            font = UIFont(descriptor: descriptor, size: fontSize)
        }

        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: uiColor(from: style.primaryColor),
        ]
        if style.underline {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if style.strikeOut {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        if style.outlineWidth > 0 {
            attrs[.strokeColor] = uiColor(from: style.outlineColor)
            attrs[.strokeWidth] = -min(4.0, style.outlineWidth * 1.2)
        }
        if style.shadowDepth > 0 {
            let shadow = NSShadow()
            shadow.shadowColor = uiColor(from: style.backColor)
            shadow.shadowOffset = CGSize(width: style.shadowDepth, height: style.shadowDepth)
            shadow.shadowBlurRadius = CGFloat(style.blurRadius)
            attrs[.shadow] = shadow
        }
        return NSAttributedString(string: run.text, attributes: attrs)
    }

    private static func placement(
        from vPlacement: VPlayerTypes.SubtitlePlacement,
        canvas: SubtitleCanvas
    ) -> SubtitlePlacement {
        let vertical: SubtitlePlacement.Vertical
        let horizontal: SubtitlePlacement.Horizontal

        switch vPlacement.alignment {
        case .topLeft, .topCenter, .topRight:
            vertical = .top
        case .middleLeft, .middleCenter, .middleRight:
            vertical = .center
        case .bottomLeft, .bottomCenter, .bottomRight:
            vertical = .bottom
        @unknown default:
            vertical = .bottom
        }

        switch vPlacement.alignment {
        case .topLeft, .middleLeft, .bottomLeft:
            horizontal = .leading
        case .topCenter, .middleCenter, .bottomCenter:
            horizontal = .center
        case .topRight, .middleRight, .bottomRight:
            horizontal = .trailing
        @unknown default:
            horizontal = .center
        }

        let scale = canvas.height > 0 ? CGFloat(360.0 / Double(canvas.height)) : 1.0
        return SubtitlePlacement(
            vertical: vertical,
            horizontal: horizontal,
            verticalMargin: max(12, CGFloat(vPlacement.margins.vertical) * scale),
            leadingMargin: max(12, CGFloat(vPlacement.margins.left) * scale),
            trailingMargin: max(12, CGFloat(vPlacement.margins.right) * scale)
        )
    }

    private static func placement(from bitmap: SubtitleBitmap) -> SubtitlePlacement? {
        guard bitmap.canvas.height > 0, bitmap.canvas.width > 0 else { return nil }
        let centerY = (bitmap.rect.y + bitmap.rect.height / 2.0) / Double(bitmap.canvas.height)
        let vertical: SubtitlePlacement.Vertical
        if centerY < 0.33 {
            vertical = .top
        } else if centerY < 0.66 {
            vertical = .center
        } else {
            vertical = .bottom
        }
        return SubtitlePlacement(
            vertical: vertical,
            horizontal: .center,
            verticalMargin: 24,
            leadingMargin: 24,
            trailingMargin: 24
        )
    }

    private static func uiColor(from color: SubtitleColor) -> UIColor {
        UIColor(
            red: CGFloat(color.red) / 255.0,
            green: CGFloat(color.green) / 255.0,
            blue: CGFloat(color.blue) / 255.0,
            alpha: CGFloat(color.alpha) / 255.0
        )
    }
}

/// 进程内按需注册内嵌字幕字体（数据由 VPlayer 提供，宿主负责注册，避免重复注册报错）。
final class SubtitleFontRegistry: @unchecked Sendable {
    static let shared = SubtitleFontRegistry()

    private let lock = NSLock()
    private var registeredHashes: Set<Int> = []

    func register(_ fonts: [SubtitleFontResource]) {
        for font in fonts {
            let key = font.data.hashValue ^ font.name.hashValue
            lock.lock()
            let inserted = registeredHashes.insert(key).inserted
            lock.unlock()
            guard inserted else { continue }
            guard let provider = CGDataProvider(data: font.data as CFData),
                  let cgFont = CGFont(provider) else { continue }
            var error: Unmanaged<CFError>?
            _ = CTFontManagerRegisterGraphicsFont(cgFont, &error)
        }
    }
}
