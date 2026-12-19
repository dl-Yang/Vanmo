import AppKit
import SwiftUI
import VanmoCore
import VPlayerTypes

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
    var verticalMarginRatio: CGFloat? = nil
}

struct MacBitmapSubtitleMetadata: Equatable {
    let canvasSize: CGSize
    let rect: CGRect
}

struct MacSubtitleContent: Equatable {
    var text: String?
    var attributedText: NSAttributedString?
    var image: NSImage?
    var placement: MacSubtitlePlacement?
    var bitmapMetadata: MacBitmapSubtitleMetadata?
    var vplayerEvents: [SubtitleEvent]?

    var isEmpty: Bool {
        text == nil
            && attributedText == nil
            && image == nil
            && (vplayerEvents?.isEmpty ?? true)
    }

    var richAttributedText: NSAttributedString? {
        guard let attributedText else { return nil }
        let visibleText = attributedText.string
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return visibleText.isEmpty ? nil : attributedText
    }

    static func == (lhs: MacSubtitleContent, rhs: MacSubtitleContent) -> Bool {
        lhs.text == rhs.text
            && attributedTextEquals(lhs.attributedText, rhs.attributedText)
            && lhs.image === rhs.image
            && lhs.placement == rhs.placement
            && lhs.bitmapMetadata == rhs.bitmapMetadata
            && lhs.vplayerEvents == rhs.vplayerEvents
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
        if let events = content?.vplayerEvents, !events.isEmpty {
            VPlayerSubtitleOverlay(events: events, hostStyle: hostStylePreference)
        } else {
            GeometryReader { proxy in
                let viewportSize = proxy.size
                VStack {
                    switch verticalPlacement {
                    case .top:
                        positionedBody(viewportSize: viewportSize)
                            .padding(.top, resolvedVerticalMargin(viewportHeight: viewportSize.height))
                        Spacer()
                    case .center:
                        Spacer()
                        positionedBody(viewportSize: viewportSize)
                        Spacer()
                    case .bottom:
                        Spacer()
                        positionedBody(viewportSize: viewportSize)
                            .padding(.bottom, resolvedVerticalMargin(viewportHeight: viewportSize.height))
                    }
                }
                .frame(width: viewportSize.width, height: viewportSize.height)
            }
            .allowsHitTesting(false)
        }
    }

    private var hostStylePreference: SubtitleHostStylePreference {
        let outline: SubtitleHostStylePreference.OutlineWeight
        switch style.outlineWeight {
        case .none: outline = .none
        case .light: outline = .light
        case .medium: outline = .medium
        case .heavy: outline = .heavy
        }
        return SubtitleHostStylePreference(
            fontSize: style.fontSize,
            textColor: style.textColor,
            backgroundColor: style.backgroundColor,
            bottomPadding: style.verticalPadding,
            isTopPosition: style.position == .top,
            outlineWeight: outline
        )
    }

    private var verticalPlacement: MacSubtitlePlacement.Vertical {
        if let placement = content?.placement {
            return placement.vertical
        }
        return style.position == .top ? .top : .bottom
    }

    private func resolvedVerticalMargin(viewportHeight: CGFloat) -> CGFloat {
        if let ratio = content?.placement?.verticalMarginRatio, viewportHeight > 0 {
            let scaled = viewportHeight * ratio
            return min(max(24, scaled), max(24, viewportHeight * 0.18))
        }
        return content?.placement?.verticalMargin ?? style.verticalPadding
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

    private func positionedBody(viewportSize: CGSize) -> some View {
        let padding = horizontalPadding
        let availableWidth = max(120, viewportSize.width - padding.leading - padding.trailing)
        return subtitleBody(availableWidth: availableWidth, viewportSize: viewportSize)
            .frame(maxWidth: .infinity, alignment: horizontalAlignment)
            .padding(padding)
    }

    @ViewBuilder
    private func subtitleBody(availableWidth: CGFloat, viewportSize: CGSize) -> some View {
        if let content, !content.isEmpty {
            Group {
                if let attributedText = content.richAttributedText {
                    attributedSubtitleLabel(attributedText)
                } else if let image = content.image {
                    MacBitmapSubtitleView(
                        image: image,
                        metadata: content.bitmapMetadata,
                        fontSize: style.fontSize,
                        availableWidth: availableWidth,
                        viewportSize: viewportSize
                    )
                } else if let attributedText = content.attributedText {
                    attributedSubtitleLabel(attributedText)
                } else if let text = content.text, !text.isEmpty {
                    Text(text)
                        .font(.system(size: style.fontSize, weight: .medium))
                        .foregroundStyle(style.textColor)
                        .multilineTextAlignment(.center)
                        .shadow(color: outlineColor, radius: outlineRadius, x: 0, y: 0)
                        .shadow(color: outlineColor, radius: outlineRadius, x: 0, y: 0)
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

    private var outlineColor: Color {
        style.outlineWeight == .none ? .clear : Color.black.opacity(0.92)
    }

    private var outlineRadius: CGFloat {
        style.outlineWeight.shadowRadius
    }

    private func attributedSubtitleLabel(_ attributedText: NSAttributedString) -> some View {
        MacAttributedSubtitleLabel(attributedText: attributedText, style: style)
            .fixedSize(horizontal: false, vertical: true)
            .shadow(color: outlineColor, radius: outlineRadius, x: 0, y: 0)
            .shadow(color: outlineColor, radius: outlineRadius, x: 0, y: 0)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(style.backgroundColor)
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

private struct MacBitmapSubtitleView: View {
    let image: NSImage
    let metadata: MacBitmapSubtitleMetadata?
    let fontSize: CGFloat
    let availableWidth: CGFloat
    let viewportSize: CGSize

    private var resolvedSize: CGSize {
        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGSize(width: 1, height: 1)
        }
        let aspectRatio = imageSize.width / imageSize.height
        let clampedFontSize = min(max(fontSize, 12), 36)
        let maxWidth = max(120, availableWidth)
        let maxHeight = max(60, viewportSize.height * 0.38)

        var targetWidth: CGFloat
        if let metadata,
           metadata.canvasSize.width > 1,
           metadata.canvasSize.height > 1,
           viewportSize.width > 1,
           viewportSize.height > 1 {
            let canvasAspect = metadata.canvasSize.width / metadata.canvasSize.height
            let videoDisplayWidth = min(viewportSize.width, viewportSize.height * canvasAspect)
            let authoredWidth = metadata.rect.width > 1 ? metadata.rect.width : imageSize.width
            let naturalWidth = videoDisplayWidth * (authoredWidth / metadata.canvasSize.width)
            let userScale: CGFloat = if clampedFontSize <= 18 {
                0.67 + ((clampedFontSize - 12) / 6.0) * 0.33
            } else {
                1.0 + ((clampedFontSize - 18) / 18.0) * 0.65
            }
            targetWidth = max(48, naturalWidth * userScale)
        } else {
            let relativeScale = 0.5 + ((clampedFontSize - 12) / 24.0) * 0.5
            let fittedWidth = min(imageSize.width, maxWidth)
            targetWidth = max(1, fittedWidth * relativeScale)
        }

        if targetWidth > maxWidth {
            targetWidth = maxWidth
        }
        var targetHeight = max(1, targetWidth / aspectRatio)
        if targetHeight > maxHeight {
            targetHeight = maxHeight
            targetWidth = max(1, targetHeight * aspectRatio)
        }
        return CGSize(width: targetWidth, height: targetHeight)
    }

    var body: some View {
        let size = resolvedSize
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size.width, height: size.height)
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

enum MacSubtitleOutlineWeight: String, CaseIterable, Identifiable {
    case none, light, medium, heavy

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return L10n.tr("无")
        case .light: return L10n.tr("细")
        case .medium: return L10n.tr("中")
        case .heavy: return L10n.tr("粗")
        }
    }

    var shadowRadius: CGFloat {
        switch self {
        case .none: return 0
        case .light: return 0.9
        case .medium: return 1.8
        case .heavy: return 3.0
        }
    }

    var next: MacSubtitleOutlineWeight {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .medium }
        return all[(idx + 1) % all.count]
    }
}

struct MacSubtitleStyle: Equatable {
    var fontSize: CGFloat = 18
    var textColor: Color = .white
    var backgroundColor: Color = Color.black.opacity(0.6)
    var verticalPadding: CGFloat = 120
    var position: MacSubtitlePosition = .bottom
    var outlineWeight: MacSubtitleOutlineWeight = .medium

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
    static let outlineWeightKey = "subtitle.outlineWeight"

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
        if let raw = defaults.string(forKey: outlineWeightKey),
           let weight = MacSubtitleOutlineWeight(rawValue: raw) {
            style.outlineWeight = weight
        }
        return style
    }

    static func save(_ style: MacSubtitleStyle) {
        let defaults = UserDefaults.standard
        defaults.set(Double(style.fontSize), forKey: fontSizeKey)
        defaults.set(style.textColor.rgbaHex, forKey: textColorKey)
        defaults.set(style.backgroundColor.rgbaHex, forKey: backgroundColorKey)
        defaults.set(style.position.rawValue, forKey: positionKey)
        defaults.set(style.outlineWeight.rawValue, forKey: outlineWeightKey)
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
