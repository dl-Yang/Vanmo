import AppKit
import SwiftUI
import VanmoCore

struct MacSubtitlePlacement: Equatable {
    enum Vertical: Equatable {
        case top, center, bottom
    }

    enum Horizontal: Equatable {
        case leading, center, trailing
    }

    let vertical: Vertical
    let horizontal: Horizontal
    let verticalMargin: CGFloat
    let leadingMargin: CGFloat
    let trailingMargin: CGFloat
}

struct MacSubtitleContent: Equatable {
    var text: String?
    var attributedText: NSAttributedString?
    var image: NSImage?
    var placement: MacSubtitlePlacement?

    var isEmpty: Bool { text == nil && attributedText == nil && image == nil }

    static func == (lhs: MacSubtitleContent, rhs: MacSubtitleContent) -> Bool {
        lhs.text == rhs.text
            && attributedTextEquals(lhs.attributedText, rhs.attributedText)
            && lhs.image === rhs.image
            && lhs.placement == rhs.placement
    }

    private static func attributedTextEquals(_ lhs: NSAttributedString?, _ rhs: NSAttributedString?) -> Bool {
        switch (lhs, rhs) {
        case (.none, .none):
            return true
        case (.some(let lhs), .some(let rhs)):
            return lhs.isEqual(rhs)
        default:
            return false
        }
    }
}

struct MacSubtitleOverlayView: View {
    let content: MacSubtitleContent?
    let style: MacSubtitleStyle

    var body: some View {
        VStack {
            switch verticalPlacement {
            case .top:
                positionedBody
                    .padding(.top, verticalMargin)
                Spacer()
            case .center:
                Spacer()
                positionedBody
                Spacer()
            case .bottom:
                Spacer()
                positionedBody
                    .padding(.bottom, verticalMargin)
            }
        }
        .allowsHitTesting(false)
    }

    private var verticalPlacement: MacSubtitlePlacement.Vertical {
        if let placement = content?.placement {
            return placement.vertical
        }
        return style.position == .top ? .top : .bottom
    }

    private var verticalMargin: CGFloat {
        content?.placement?.verticalMargin ?? style.verticalPadding
    }

    private var horizontalAlignment: Alignment {
        switch content?.placement?.horizontal {
        case .leading: return .leading
        case .trailing: return .trailing
        case .center, .none: return .center
        }
    }

    private var horizontalPadding: EdgeInsets {
        guard let placement = content?.placement else {
            return EdgeInsets(top: 0, leading: 24, bottom: 0, trailing: 24)
        }
        return EdgeInsets(
            top: 0,
            leading: max(24, placement.leadingMargin),
            bottom: 0,
            trailing: max(24, placement.trailingMargin)
        )
    }

    private var positionedBody: some View {
        subtitleBody
            .frame(maxWidth: .infinity, alignment: horizontalAlignment)
            .padding(horizontalPadding)
    }

    @ViewBuilder
    private var subtitleBody: some View {
        if let content, !content.isEmpty {
            Group {
                if let image = content.image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 960, maxHeight: 280)
                } else if let attributedText = content.attributedText {
                    MacAttributedSubtitleLabel(attributedText: attributedText, style: style)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(style.backgroundColor)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else if let text = content.text, !text.isEmpty {
                    Text(text)
                        .font(.system(size: style.fontSize, weight: .medium))
                        .foregroundStyle(style.textColor)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(style.backgroundColor)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
            .transition(.opacity)
            .animation(.easeInOut(duration: 0.15), value: content.text)
        }
    }
}

private struct MacAttributedSubtitleLabel: NSViewRepresentable {
    let attributedText: NSAttributedString
    let style: MacSubtitleStyle

    func makeNSView(context: Context) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.isEditable = false
        label.isSelectable = false
        label.isBordered = false
        label.drawsBackground = false
        label.alignment = .center
        label.lineBreakMode = .byWordWrapping
        return label
    }

    func updateNSView(_ label: NSTextField, context: Context) {
        let styledText = NSMutableAttributedString(attributedString: attributedText)
        let fullRange = NSRange(location: 0, length: styledText.length)
        guard fullRange.length > 0 else {
            label.attributedStringValue = styledText
            return
        }
        styledText.enumerateAttribute(.font, in: fullRange) { value, range, _ in
            let existing = value as? NSFont
            let targetSize = existing.map { max(12, $0.pointSize * (style.fontSize / 18.0)) } ?? style.fontSize
            let font: NSFont
            if let existing {
                font = NSFontManager.shared.convert(existing, toSize: targetSize)
            } else {
                font = NSFont.systemFont(ofSize: targetSize, weight: .medium)
            }
            styledText.addAttribute(.font, value: font, range: range)
        }
        styledText.enumerateAttribute(.foregroundColor, in: fullRange) { value, range, _ in
            if value == nil {
                styledText.addAttribute(.foregroundColor, value: NSColor(style.textColor), range: range)
            }
        }
        label.attributedStringValue = styledText
    }
}

struct MacSubtitleStyle: Equatable {
    var fontSize: CGFloat = 18
    var textColor: Color = .white
    var backgroundColor: Color = Color.black.opacity(0.6)
    var verticalPadding: CGFloat = 120
    var position: MacSubtitlePosition = .bottom

    enum MacSubtitlePosition: String {
        case top
        case bottom
    }
}

enum MacSubtitleStylePreferences {
    static let fontSizeKey = "subtitle.fontSize"
    static let textColorKey = "subtitle.textColorHex"
    static let backgroundColorKey = "subtitle.backgroundColorHex"
    static let positionKey = "subtitle.position"

    static func load() -> MacSubtitleStyle {
        let defaults = UserDefaults.standard
        var style = MacSubtitleStyle()
        if let fontSize = defaults.object(forKey: fontSizeKey) as? Double {
            style.fontSize = fontSize
        }
        if let hex = defaults.string(forKey: textColorKey), let color = color(fromHex: hex) {
            style.textColor = color
        }
        if let hex = defaults.string(forKey: backgroundColorKey), let color = color(fromHex: hex) {
            style.backgroundColor = color
        }
        if let raw = defaults.string(forKey: positionKey) {
            style.position = raw == "top" ? .top : .bottom
        }
        return style
    }

    static func save(_ style: MacSubtitleStyle) {
        let defaults = UserDefaults.standard
        defaults.set(Double(style.fontSize), forKey: fontSizeKey)
        defaults.set(style.textColor.rgbaHex, forKey: textColorKey)
        defaults.set(style.backgroundColor.rgbaHex, forKey: backgroundColorKey)
        defaults.set(style.position.rawValue, forKey: positionKey)
    }

    private static func color(fromHex hex: String) -> Color? {
        var sanitized = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.hasPrefix("#") { sanitized.removeFirst() }
        guard sanitized.count == 8, let value = UInt64(sanitized, radix: 16) else { return nil }
        let r = Double((value >> 24) & 0xFF) / 255
        let g = Double((value >> 16) & 0xFF) / 255
        let b = Double((value >> 8) & 0xFF) / 255
        let a = Double(value & 0xFF) / 255
        return Color(red: r, green: g, blue: b, opacity: a)
    }
}
