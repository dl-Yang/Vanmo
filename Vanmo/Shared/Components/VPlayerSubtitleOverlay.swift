import SwiftUI
import VPlayerTypes
#if canImport(AppKit)
import AppKit
private typealias PlatformFont = NSFont
private typealias PlatformColor = NSColor
#elseif canImport(UIKit)
import UIKit
private typealias PlatformFont = UIFont
private typealias PlatformColor = UIColor
#endif

/// 宿主字幕外观偏好（与平台具体的 `SubtitleStyle` / `MacSubtitleStyle` 解耦，供双端共用绘制层使用）。
struct SubtitleHostStylePreference: Equatable {
    enum OutlineWeight: Equatable {
        case none, light, medium, heavy

        var shadowRadius: CGFloat {
            switch self {
            case .none: return 0
            case .light: return 0.9
            case .medium: return 1.8
            case .heavy: return 3.0
            }
        }
    }

    var fontSize: CGFloat = 18
    var textColor: Color = .white
    var textRed: UInt8 = 255
    var textGreen: UInt8 = 255
    var textBlue: UInt8 = 255
    var textAlpha: UInt8 = 255
    var backgroundColor: Color = Color.black.opacity(0.6)
    var backgroundAlpha: Double = 0.6
    var bottomPadding: CGFloat = 40
    var isTopPosition: Bool = false
    var outlineWeight: OutlineWeight = .medium

    static let `default` = SubtitleHostStylePreference()

    init(
        fontSize: CGFloat = 18,
        textColor: Color = .white,
        backgroundColor: Color = Color.black.opacity(0.6),
        bottomPadding: CGFloat = 40,
        isTopPosition: Bool = false,
        outlineWeight: OutlineWeight = .medium
    ) {
        self.fontSize = fontSize
        self.textColor = textColor
        let textRGBA = Self.extractRGBA(from: textColor, fallback: (255, 255, 255, 255))
        self.textRed = textRGBA.0
        self.textGreen = textRGBA.1
        self.textBlue = textRGBA.2
        self.textAlpha = textRGBA.3
        self.backgroundColor = backgroundColor
        let bgRGBA = Self.extractRGBA(from: backgroundColor, fallback: (0, 0, 0, 153))
        self.backgroundAlpha = Double(bgRGBA.3) / 255.0
        self.bottomPadding = bottomPadding
        self.isTopPosition = isTopPosition
        self.outlineWeight = outlineWeight
    }

    private static func extractRGBA(
        from color: Color,
        fallback: (UInt8, UInt8, UInt8, UInt8)
    ) -> (UInt8, UInt8, UInt8, UInt8) {
        let clampByte: (CGFloat) -> UInt8 = { value in
            UInt8(max(0, min(255, Int((value * 255).rounded()))))
        }
        #if canImport(AppKit)
        guard let srgb = NSColor(color).usingColorSpace(.sRGB) else { return fallback }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (clampByte(r), clampByte(g), clampByte(b), clampByte(a))
        #elseif canImport(UIKit)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return fallback }
        return (clampByte(r), clampByte(g), clampByte(b), clampByte(a))
        #else
        return fallback
        #endif
    }
}

/// Aspect-fit mapping shared by text and bitmap events. Independent X/Y scaling
/// distorts PGS images and places them differently from text on letterboxed video.
struct SubtitleCanvasMapping: Equatable {
    let scale: CGFloat
    let origin: CGPoint

    init(canvas: SubtitleCanvas, in size: CGSize) {
        let width = max(CGFloat(canvas.width), 1)
        let height = max(CGFloat(canvas.height), 1)
        let candidate = min(size.width / width, size.height / height)
        scale = candidate.isFinite && candidate > 0 ? candidate : 1
        origin = CGPoint(x: (size.width - width * scale) / 2, y: (size.height - height * scale) / 2)
    }

    func point(_ point: SubtitlePoint) -> CGPoint {
        CGPoint(x: origin.x + CGFloat(point.x) * scale, y: origin.y + CGFloat(point.y) * scale)
    }
}

private struct SubtitleMeasuredSizePreference: PreferenceKey {
    static let defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

private enum HostDialogueSlot: Hashable, CaseIterable {
    case topLeading
    case topCenter
    case topTrailing
    case bottomLeading
    case bottomCenter
    case bottomTrailing

    var isTop: Bool {
        switch self {
        case .topLeading, .topCenter, .topTrailing: true
        case .bottomLeading, .bottomCenter, .bottomTrailing: false
        }
    }

    var horizontalAlignment: HorizontalAlignment {
        switch self {
        case .topLeading, .bottomLeading: .leading
        case .topTrailing, .bottomTrailing: .trailing
        case .topCenter, .bottomCenter: .center
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .topLeading, .bottomLeading: .leading
        case .topTrailing, .bottomTrailing: .trailing
        case .topCenter, .bottomCenter: .center
        }
    }

    var containerAlignment: Alignment {
        switch self {
        case .topLeading: .topLeading
        case .topCenter: .top
        case .topTrailing: .topTrailing
        case .bottomLeading: .bottomLeading
        case .bottomCenter: .bottom
        case .bottomTrailing: .bottomTrailing
        }
    }
}

private struct HostDialogueEntry: Identifiable {
    let id: Int
    let text: SubtitleText
    let slot: HostDialogueSlot
}

/// 跨平台共用的 VPlayer 参考字幕绘制层（基于 `Demo/Sources/SubtitleOverlay.swift`）。
/// - 对带显式作者布局/定位/动画/裁剪/几何变换的特效字幕（`\pos`、`\move`、`\fad`、`\t`、`\clip`、`\an` 等）
///   以及 ASS 垂直居中对齐样式（`middle*`），完整按统一 aspect-fit 画布及原作者样式绘制。
/// - 对常规对话字幕（包括外挂 SRT/VTT、FFmpeg 内嵌 SRT/mov_text/WebVTT 及无定位普通 ASS 对白），
///   实时应用宿主的字号、文字颜色、描边权重、背景颜色与顶部/底部位置偏好，并按槽位自动垂直堆叠避免重叠。
struct VPlayerSubtitleOverlay: View {
    let events: [SubtitleEvent]
    var hostStyle: SubtitleHostStylePreference = .default

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                if geometry.size.width > 1, geometry.size.height > 1 {
                    let hostGroups = groupedHostDialogues(in: events)
                    ForEach(HostDialogueSlot.allCases, id: \.self) { slot in
                        if let entries = hostGroups[slot], !entries.isEmpty {
                            VStack(alignment: slot.horizontalAlignment, spacing: 8) {
                                ForEach(entries) { entry in
                                    HostDialogueBubbleView(
                                        text: entry.text,
                                        textAlignment: slot.textAlignment,
                                        hostStyle: hostStyle
                                    )
                                }
                            }
                            .padding(.leading, 24)
                            .padding(.trailing, 24)
                            .padding(.top, slot.isTop ? hostStyle.bottomPadding : 0)
                            .padding(.bottom, slot.isTop ? 0 : hostStyle.bottomPadding)
                            .frame(
                                width: geometry.size.width,
                                height: geometry.size.height,
                                alignment: slot.containerAlignment
                            )
                        }
                    }

                    ForEach(events, id: \.id) { event in
                        switch event.content {
                        case .text(let text) where Self.isAuthorPositionedOrAnimated(text):
                            SubtitleTextView(
                                text: text,
                                containerSize: geometry.size,
                                hostStyle: hostStyle
                            )
                        case .text:
                            EmptyView()
                        case .bitmap(let bitmap):
                            bitmapView(bitmap, in: geometry.size)
                        @unknown default:
                            EmptyView()
                        }
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(events.compactMap { event in
            guard case .text(let text) = event.content else { return nil }
            return text.plainText
        }.joined(separator: "\n")))
        .accessibilityHidden(events.isEmpty)
        .accessibilityIdentifier("subtitleOverlay")
    }

    private func resolvedHostSlot(for text: SubtitleText) -> HostDialogueSlot {
        switch text.placement.alignment {
        case .bottomLeft, .topLeft:
            return hostStyle.isTopPosition ? .topLeading : .bottomLeading
        case .bottomRight, .topRight:
            return hostStyle.isTopPosition ? .topTrailing : .bottomTrailing
        default:
            return hostStyle.isTopPosition ? .topCenter : .bottomCenter
        }
    }

    private func groupedHostDialogues(in events: [SubtitleEvent]) -> [HostDialogueSlot: [HostDialogueEntry]] {
        var groups: [HostDialogueSlot: [HostDialogueEntry]] = [:]
        for event in events {
            guard case .text(let text) = event.content,
                  !Self.isAuthorPositionedOrAnimated(text) else {
                continue
            }
            let slot = resolvedHostSlot(for: text)
            groups[slot, default: []].append(HostDialogueEntry(id: event.id, text: text, slot: slot))
        }
        for (slot, entries) in groups where entries.count > 1 {
            groups[slot] = entries.sorted { lhs, rhs in
                let lm = lhs.text.placement.margins.vertical
                let rm = rhs.text.placement.margins.vertical
                if abs(lm - rm) > 0.5 {
                    return slot.isTop ? (lm < rm) : (lm > rm)
                }
                return slot.isTop ? (lhs.id < rhs.id) : (lhs.id > rhs.id)
            }
        }
        return groups
    }

    static func hasGeometricTransform(_ style: VPlayerTypes.SubtitleStyle) -> Bool {
        abs(style.scaleX - 1) > 0.0001
            || abs(style.scaleY - 1) > 0.0001
            || abs(style.shearX) > 0.0001
            || abs(style.shearY) > 0.0001
            || abs(style.rotationZ) > 0.0001
            || abs(style.rotationX) > 0.0001
            || abs(style.rotationY) > 0.0001
    }

    static func isMiddleAligned(_ alignment: VPlayerTypes.SubtitleAlignment) -> Bool {
        switch alignment {
        case .middleLeft, .middleCenter, .middleRight:
            return true
        default:
            return false
        }
    }

    static func isAuthorPositionedOrAnimated(_ text: SubtitleText) -> Bool {
        text.hasExplicitPlacement
            || text.placement.position != nil
            || isMiddleAligned(text.placement.alignment)
            || text.motion != nil
            || text.fade != nil
            || !text.transforms.isEmpty
            || text.placement.clip != nil
            || hasGeometricTransform(text.style)
            || text.runs.contains { hasGeometricTransform($0.style) }
    }

    private func bitmapView(_ bitmap: SubtitleBitmap, in size: CGSize) -> some View {
        let mapping = SubtitleCanvasMapping(canvas: bitmap.canvas, in: size)
        let baseWidth = max(1, CGFloat(bitmap.rect.width) * mapping.scale)
        let baseHeight = max(1, CGFloat(bitmap.rect.height) * mapping.scale)
        let baseX = mapping.origin.x + CGFloat(bitmap.rect.x) * mapping.scale
        let baseY = mapping.origin.y + CGFloat(bitmap.rect.y) * mapping.scale

        let clampedFont = min(max(hostStyle.fontSize, 12), 36)
        let userScale: CGFloat
        if abs(clampedFont - 18) < 0.01 {
            userScale = 1
        } else if clampedFont < 18 {
            userScale = 0.67 + ((clampedFont - 12) / 6) * 0.33
        } else {
            userScale = 1.0 + ((clampedFont - 18) / 18) * 0.65
        }

        let rect: CGRect
        if abs(userScale - 1) < 0.001 || size.width <= 24 || size.height <= 16 {
            rect = CGRect(x: baseX, y: baseY, width: baseWidth, height: baseHeight)
        } else {
            let safeWidth = max(1, size.width - 24)
            let safeHeight = max(1, size.height - 16)
            let aspectRatio = baseWidth / baseHeight
            var targetWidth = min(baseWidth * userScale, safeWidth)
            var targetHeight = max(1, targetWidth / aspectRatio)
            if targetHeight > safeHeight {
                targetHeight = safeHeight
                targetWidth = max(1, targetHeight * aspectRatio)
            }
            let centerX = baseX + baseWidth / 2
            let clampedX = min(max(12, centerX - targetWidth / 2), max(12, size.width - 12 - targetWidth))
            let isBottomHalf = (baseY + baseHeight / 2) >= (size.height / 2)
            let preferredY = isBottomHalf ? (baseY + baseHeight - targetHeight) : baseY
            let clampedY = min(max(8, preferredY), max(8, size.height - 8 - targetHeight))
            rect = CGRect(x: clampedX, y: clampedY, width: targetWidth, height: targetHeight)
        }

        return Image(decorative: bitmap.image, scale: 1)
            .resizable()
            .interpolation(.high)
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX, y: rect.minY)
    }
}

private struct HostDialogueBubbleView: View {
    let text: SubtitleText
    let textAlignment: TextAlignment
    let hostStyle: SubtitleHostStylePreference

    var body: some View {
        let attributed = VPlayerSubtitleOverlay.hostStyledAttributedString(from: text, hostStyle: hostStyle)
        let outlineColor: Color = hostStyle.outlineWeight == .none ? .clear : Color.black.opacity(0.92)
        let outlineRadius = hostStyle.outlineWeight.shadowRadius
        let outlined = Text(attributed)
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .shadow(color: outlineColor, radius: outlineRadius, x: 0, y: 0)
            .shadow(color: outlineColor, radius: outlineRadius, x: 0, y: 0)

        if hostStyle.backgroundAlpha > 0.005 {
            outlined
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(hostStyle.backgroundColor)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            outlined
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
    }
}

private struct SubtitleTextView: View {
    let text: SubtitleText
    let containerSize: CGSize
    let hostStyle: SubtitleHostStylePreference
    @State private var measuredSize: CGSize = .zero

    private var mapping: SubtitleCanvasMapping {
        SubtitleCanvasMapping(canvas: text.canvas, in: containerSize)
    }

    private var alignment: Alignment {
        switch text.placement.alignment {
        case .topLeft: .topLeading
        case .topCenter: .top
        case .topRight: .topTrailing
        case .middleLeft: .leading
        case .middleCenter: .center
        case .middleRight: .trailing
        case .bottomLeft: .bottomLeading
        case .bottomCenter: .bottom
        case .bottomRight: .bottomTrailing
        @unknown default: .bottom
        }
    }

    private var textAlignment: TextAlignment {
        switch text.placement.alignment {
        case .topLeft, .middleLeft, .bottomLeft: .leading
        case .topRight, .middleRight, .bottomRight: .trailing
        default: .center
        }
    }

    private var unitAnchor: UnitPoint {
        switch text.placement.alignment {
        case .topLeft: .topLeading
        case .topCenter: .top
        case .topRight: .topTrailing
        case .middleLeft: .leading
        case .middleCenter: .center
        case .middleRight: .trailing
        case .bottomLeft: .bottomLeading
        case .bottomCenter: .bottom
        case .bottomRight: .bottomTrailing
        @unknown default: .bottom
        }
    }

    private var isTopAligned: Bool {
        [.topLeft, .topCenter, .topRight].contains(text.placement.alignment)
    }

    private var isBottomAligned: Bool {
        [.bottomLeft, .bottomCenter, .bottomRight].contains(text.placement.alignment)
    }

    private var effectiveGeometryStyle: VPlayerTypes.SubtitleStyle {
        text.runs.first?.style ?? text.style
    }

    var body: some View {
        let attributed = VPlayerSubtitleOverlay.attributedString(from: text, scale: mapping.scale)
        let base = Text(attributed)
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: SubtitleMeasuredSizePreference.self, value: proxy.size)
                }
            )
            .onPreferenceChange(SubtitleMeasuredSizePreference.self) { size in
                if measuredSize != size {
                    measuredSize = size
                }
            }
            .modifier(SubtitleGeometryEffect(style: effectiveGeometryStyle, anchor: unitAnchor))

        return ZStack(alignment: .topLeading) {
            if let position = text.placement.position {
                let anchor = mapping.point(position)
                let center = absoluteCenter(anchor: anchor, measured: measuredSize)
                base
                    .position(x: center.x, y: center.y)
                    .opacity(measuredSize == .zero ? 0 : 1)
                    .animation(nil, value: measuredSize)
            } else {
                base
                    .padding(.leading, CGFloat(text.placement.margins.left) * mapping.scale)
                    .padding(.trailing, CGFloat(text.placement.margins.right) * mapping.scale)
                    .padding(.top, isTopAligned ? CGFloat(text.placement.margins.vertical) * mapping.scale : 0)
                    .padding(.bottom, isBottomAligned ? CGFloat(text.placement.margins.vertical) * mapping.scale : 0)
                    .frame(
                        width: CGFloat(text.canvas.width) * mapping.scale,
                        height: CGFloat(text.canvas.height) * mapping.scale,
                        alignment: alignment
                    )
                    .offset(x: mapping.origin.x, y: mapping.origin.y)
            }
        }
        .frame(width: containerSize.width, height: containerSize.height, alignment: .topLeading)
        .modifier(SubtitleClipModifier(clip: text.placement.clip, mapping: mapping, containerSize: containerSize))
    }

    private func absoluteCenter(anchor: CGPoint, measured: CGSize) -> CGPoint {
        var center = anchor
        switch text.placement.alignment {
        case .topLeft, .middleLeft, .bottomLeft:
            center.x += measured.width / 2
        case .topRight, .middleRight, .bottomRight:
            center.x -= measured.width / 2
        default:
            break
        }
        switch text.placement.alignment {
        case .topLeft, .topCenter, .topRight:
            center.y += measured.height / 2
        case .bottomLeft, .bottomCenter, .bottomRight:
            center.y -= measured.height / 2
        default:
            break
        }
        return center
    }
}

private struct SubtitleGeometryEffect: ViewModifier {
    let style: VPlayerTypes.SubtitleStyle
    let anchor: UnitPoint

    @ViewBuilder
    func body(content: Content) -> some View {
        if VPlayerSubtitleOverlay.hasGeometricTransform(style) {
            let shear = CGAffineTransform(
                a: 1,
                b: CGFloat(style.shearY),
                c: CGFloat(style.shearX),
                d: 1,
                tx: 0,
                ty: 0
            )
            content
                .scaleEffect(x: CGFloat(style.scaleX), y: CGFloat(style.scaleY), anchor: anchor)
                .transformEffect(shear)
                .rotationEffect(.degrees(-style.rotationZ), anchor: anchor)
                .rotation3DEffect(.degrees(style.rotationX), axis: (x: 1, y: 0, z: 0), anchor: anchor)
                .rotation3DEffect(.degrees(style.rotationY), axis: (x: 0, y: 1, z: 0), anchor: anchor)
        } else {
            content
        }
    }
}

private struct SubtitleClipModifier: ViewModifier {
    let clip: SubtitleRect?
    let mapping: SubtitleCanvasMapping
    let containerSize: CGSize

    @ViewBuilder
    func body(content: Content) -> some View {
        if let clip {
            let width = max(0, CGFloat(clip.width) * mapping.scale)
            let height = max(0, CGFloat(clip.height) * mapping.scale)
            let origin = mapping.point(SubtitlePoint(x: clip.x, y: clip.y))
            content.mask(
                ZStack(alignment: .topLeading) {
                    Color.white
                        .frame(width: width, height: height)
                        .offset(x: origin.x, y: origin.y)
                }
                .frame(width: containerSize.width, height: containerSize.height, alignment: .topLeading)
            )
        } else {
            content
        }
    }
}

extension VPlayerSubtitleOverlay {
    static let staticRefreshIntervalNs: UInt64 = 100_000_000
    static let animationRefreshIntervalNs: UInt64 = 33_333_333

    static func refreshInterval(events: [SubtitleEvent], isPlaying: Bool, position: Double) -> UInt64 {
        guard isPlaying else { return staticRefreshIntervalNs }
        let animated = events.contains { event in
            guard case .text(let text) = event.content else { return false }
            let elapsed = position - event.start
            if let motion = text.motion,
               elapsed >= motion.startOffset, elapsed < motion.endOffset {
                return true
            }
            if let fade = text.fade {
                if elapsed >= 0 && elapsed < fade.fadeIn { return true }
                if event.end.isFinite && event.end > position && event.end - position < fade.fadeOut { return true }
            }
            return text.transforms.contains {
                elapsed >= $0.startOffset && elapsed < $0.endOffset
            }
        }
        return animated ? animationRefreshIntervalNs : staticRefreshIntervalNs
    }

    /// Map styled runs to native text attributes, including a real filled stroke
    /// rather than approximating outlines with a collection of SwiftUI shadows.
    static func attributedString(from text: SubtitleText, scale: CGFloat) -> AttributedString {
        let runs = text.runs.isEmpty ? [SubtitleTextRun(text: text.plainText, style: text.style)] : text.runs
        let result = NSMutableAttributedString()
        for run in runs {
            let style = run.style
            let fontSize = max(1, style.fontSize * scale)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: platformFont(style: style, size: fontSize),
                .foregroundColor: platformColor(style.primaryColor),
            ]
            if style.outlineWidth > 0, style.outlineColor.alpha > 0 {
                attributes[.strokeColor] = platformColor(style.outlineColor)
                // AppKit/UIKit stroke width is a percentage of the point size;
                // negative values preserve the fill and add the outline.
                attributes[.strokeWidth] = -min(100, style.outlineWidth * 100 / max(style.fontSize, 1))
            }
            if style.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if style.strikeOut { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if style.letterSpacing != 0 { attributes[.kern] = style.letterSpacing * scale }
            if style.shearX != 0 { attributes[.obliqueness] = style.shearX }
            if style.shadowDepth > 0 || style.blurRadius > 0 {
                let shadow = NSShadow()
                let depth = style.shadowDepth * scale
                #if canImport(AppKit)
                shadow.shadowOffset = CGSize(width: depth, height: -depth)
                #else
                shadow.shadowOffset = CGSize(width: depth, height: depth)
                #endif
                shadow.shadowBlurRadius = max(0, style.blurRadius * scale)
                shadow.shadowColor = platformColor(style.backColor)
                attributes[.shadow] = shadow
            }
            result.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        return AttributedString(result)
    }

    static func hostStyledAttributedString(
        from text: SubtitleText,
        hostStyle: SubtitleHostStylePreference
    ) -> AttributedString {
        let runs = text.runs.isEmpty ? [SubtitleTextRun(text: text.plainText, style: text.style)] : text.runs
        let result = NSMutableAttributedString()
        let baseEventSize = max(text.style.fontSize, 1)
        let overrideColor = SubtitleColor(
            red: hostStyle.textRed,
            green: hostStyle.textGreen,
            blue: hostStyle.textBlue,
            alpha: hostStyle.textAlpha
        )

        for run in runs {
            let style = run.style
            let relativeRatio = style.fontSize / baseEventSize
            let fontSize = max(8, hostStyle.fontSize * relativeRatio)
            let resolvedColor = style.primaryColor == text.style.primaryColor ? overrideColor : style.primaryColor
            let resolvedFont: PlatformFont = style.fontName == "Arial"
                ? platformSystemOrNamedFont(style: style, size: fontSize)
                : platformFont(style: style, size: fontSize)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: resolvedFont,
                .foregroundColor: platformColor(resolvedColor),
            ]
            if style.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if style.strikeOut { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if style.letterSpacing != 0 {
                attributes[.kern] = style.letterSpacing * (fontSize / max(style.fontSize, 1))
            }
            if style.shearX != 0 { attributes[.obliqueness] = style.shearX }
            result.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        return AttributedString(result)
    }

    private static func platformSystemOrNamedFont(style: VPlayerTypes.SubtitleStyle, size: CGFloat) -> PlatformFont {
        #if canImport(AppKit)
        var font = NSFont.systemFont(ofSize: size, weight: style.bold ? .semibold : .medium)
        if style.bold { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if style.italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        return font
        #elseif canImport(UIKit)
        let base = UIFont.systemFont(ofSize: size, weight: style.bold ? .semibold : .medium)
        var traits = base.fontDescriptor.symbolicTraits
        if style.bold { traits.insert(.traitBold) }
        if style.italic { traits.insert(.traitItalic) }
        guard let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else { return base }
        return UIFont(descriptor: descriptor, size: size)
        #endif
    }

    private static func platformFont(style: VPlayerTypes.SubtitleStyle, size: CGFloat) -> PlatformFont {
        #if canImport(AppKit)
        var font = NSFont(name: style.fontName, size: size)
            ?? NSFont.systemFont(ofSize: size, weight: style.bold ? .semibold : .regular)
        if style.bold { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if style.italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        return font
        #elseif canImport(UIKit)
        let base = UIFont(name: style.fontName, size: size)
            ?? UIFont.systemFont(ofSize: size, weight: style.bold ? .semibold : .regular)
        var traits = base.fontDescriptor.symbolicTraits
        if style.bold { traits.insert(.traitBold) }
        if style.italic { traits.insert(.traitItalic) }
        guard let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else { return base }
        return UIFont(descriptor: descriptor, size: size)
        #endif
    }

    private static func platformColor(_ value: SubtitleColor) -> PlatformColor {
        #if canImport(AppKit)
        NSColor(
            srgbRed: Double(value.red) / 255,
            green: Double(value.green) / 255,
            blue: Double(value.blue) / 255,
            alpha: Double(value.alpha) / 255
        )
        #elseif canImport(UIKit)
        UIColor(
            red: Double(value.red) / 255,
            green: Double(value.green) / 255,
            blue: Double(value.blue) / 255,
            alpha: Double(value.alpha) / 255
        )
        #endif
    }
}

#Preview("ASS Styled & Positioned") {
    let assStyle = VPlayerTypes.SubtitleStyle(
        fontName: "HelveticaNeue",
        fontSize: 42,
        bold: true,
        primaryColor: SubtitleColor(red: 255, green: 215, blue: 100),
        outlineColor: .black,
        outlineWidth: 3,
        shadowDepth: 2,
        letterSpacing: 1.5,
        rotationZ: -6
    )
    let events = [
        SubtitleEvent(
            id: 1,
            start: 0,
            end: 5,
            content: .text(
                SubtitleText(
                    plainText: "顶部特效标题",
                    runs: [SubtitleTextRun(text: "顶部特效标题", style: assStyle)],
                    style: assStyle,
                    canvas: SubtitleCanvas(width: 1280, height: 720),
                    placement: VPlayerTypes.SubtitlePlacement(
                        alignment: .topCenter,
                        position: SubtitlePoint(x: 640, y: 110)
                    ),
                    hasExplicitPlacement: true
                )
            )
        ),
        SubtitleEvent(
            id: 2,
            start: 0,
            end: 5,
            content: .text(
                SubtitleText(
                    plainText: "这是一条普通对话字幕",
                    runs: [SubtitleTextRun(text: "这是一条普通对话字幕", style: .default)],
                    style: .default,
                    canvas: .default,
                    placement: VPlayerTypes.SubtitlePlacement(alignment: .bottomCenter)
                )
            )
        ),
    ]
    ZStack {
        Color.black.ignoresSafeArea()
        VPlayerSubtitleOverlay(events: events)
    }
    .frame(width: 640, height: 360)
}
