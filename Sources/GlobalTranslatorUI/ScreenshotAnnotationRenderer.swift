import AppKit
import CoreGraphics
import CoreText
import Foundation
import GlobalTranslatorCore
import os

public enum ScreenshotAnnotationRenderer {
    public static let defaultLineWidth: CGFloat = 3.0
    public static let defaultTextFontSize: CGFloat = 15.0
    public static let textBadgePadding = CGSize(width: 8, height: 4)
    public static let textBadgeCornerRadius: CGFloat = 5
    public static let textBadgeBorderWidth: CGFloat = 1.25
    public static let textBadgeBackgroundColor = CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.82)
    private static let minimumBadgeWidth: CGFloat = 44
    private static let maxMetricsCacheEntries = 256

    private struct FontCacheBox: @unchecked Sendable {
        var fonts: [Int: CTFont] = [:]
    }

    private struct SendableFont: @unchecked Sendable {
        let value: CTFont
    }

    private struct MetricsCacheKey: Hashable, Sendable {
        let text: String
        let fontSizeTenths: Int
        let maxWidthRounded: Int
    }

    private struct MetricsValue: Sendable {
        let badgeSize: CGSize
        let textSize: CGSize
        let padding: CGSize
    }

    private static let fontCache = OSAllocatedUnfairLock(initialState: FontCacheBox())
    private static let metricsCache = OSAllocatedUnfairLock(initialState: [MetricsCacheKey: MetricsValue]())

    public static func cgColor(for color: ScreenshotAnnotationColor) -> CGColor {
        let components = color.rgba
        return CGColor(
            srgbRed: components.red,
            green: components.green,
            blue: components.blue,
            alpha: components.alpha
        )
    }

    public static func nsColor(for color: ScreenshotAnnotationColor) -> NSColor {
        let components = color.rgba
        return NSColor(
            srgbRed: components.red,
            green: components.green,
            blue: components.blue,
            alpha: components.alpha
        )
    }

    public static func arrowPath(
        from start: CGPoint,
        to end: CGPoint,
        lineWidth: CGFloat = defaultLineWidth
    ) -> CGPath? {
        let points = ScreenshotArrowGeometry.polygonPoints(from: start, to: end, lineWidth: lineWidth)
        guard let first = points.first else { return nil }
        let path = CGMutablePath()
        path.move(to: first)
        for point in points.dropFirst() {
            path.addLine(to: point)
        }
        path.closeSubpath()
        return path
    }

    public static func textFont(size: CGFloat) -> CTFont {
        let clampedSize = max(10, size)
        let key = Int((clampedSize * 10).rounded())
        return fontCache.withLock { box -> SendableFont in
            if let cached = box.fonts[key] {
                return SendableFont(value: cached)
            }
            let base = CTFontCreateUIFontForLanguage(.system, clampedSize, nil)
                ?? CTFontCreateWithName("HelveticaNeue" as CFString, clampedSize, nil)
            let baseDescriptor = CTFontCopyFontDescriptor(base)
            let traits: [CFString: Any] = [
                kCTFontWeightTrait: NSFont.Weight.semibold.rawValue
            ]
            let attributes: [CFString: Any] = [
                kCTFontTraitsAttribute: traits
            ]
            let weightedDescriptor = CTFontDescriptorCreateCopyWithAttributes(baseDescriptor, attributes as CFDictionary)
            let created = CTFontCreateWithFontDescriptor(weightedDescriptor, clampedSize, nil)
            if box.fonts.count >= 32 {
                box.fonts.removeAll(keepingCapacity: true)
            }
            box.fonts[key] = created
            return SendableFont(value: created)
        }.value
    }

    public static func textBadgeMetrics(
        text: String,
        fontSize: CGFloat,
        maxWidth: CGFloat
    ) -> (badgeSize: CGSize, textSize: CGSize, padding: CGSize) {
        let effectiveMaxTextWidth = max(minimumBadgeWidth, maxWidth - textBadgePadding.width * 2)
        let key = MetricsCacheKey(
            text: text,
            fontSizeTenths: Int((max(10, fontSize) * 10).rounded()),
            maxWidthRounded: Int(effectiveMaxTextWidth.rounded())
        )
        if let cached = metricsCache.withLock({ $0[key] }) {
            return (cached.badgeSize, cached.textSize, cached.padding)
        }
        let attrString = makeAttributedString(text: text, fontSize: fontSize, color: .red)
        let framesetter = CTFramesetterCreateWithAttributedString(attrString)
        let constraint = CGSize(width: effectiveMaxTextWidth, height: 10_000)
        var fitRange = CFRange(location: 0, length: 0)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            constraint,
            &fitRange
        )
        let textWidth = ceil(max(12, suggested.width))
        let textHeight = ceil(max(fontSize * 1.25, suggested.height))
        let badgeSize = CGSize(
            width: textWidth + textBadgePadding.width * 2,
            height: textHeight + textBadgePadding.height * 2
        )
        let computed = MetricsValue(
            badgeSize: badgeSize,
            textSize: CGSize(width: textWidth, height: textHeight),
            padding: textBadgePadding
        )
        metricsCache.withLock { cache in
            if cache.count >= maxMetricsCacheEntries {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = computed
        }
        return (computed.badgeSize, computed.textSize, computed.padding)
    }

    public static func textBadgeRect(
        topLeft: CGPoint,
        text: String,
        fontSize: CGFloat,
        containerWidth: CGFloat
    ) -> CGRect {
        let availableWidth = max(minimumBadgeWidth + textBadgePadding.width * 2, containerWidth - topLeft.x - 4)
        let metrics = textBadgeMetrics(text: text, fontSize: fontSize, maxWidth: availableWidth)
        return CGRect(
            x: topLeft.x,
            y: topLeft.y - metrics.badgeSize.height,
            width: metrics.badgeSize.width,
            height: metrics.badgeSize.height
        )
    }

    public static func draw(
        annotations: [ScreenshotAnnotationItem],
        in context: CGContext,
        containerWidth: CGFloat,
        editingTextItemID: UUID? = nil,
        shadowEnabled: Bool = true
    ) {
        for item in annotations {
            if case .text = item.kind, item.id == editingTextItemID {
                continue
            }
            draw(
                item: item,
                in: context,
                containerWidth: containerWidth,
                shadowEnabled: shadowEnabled
            )
        }
    }

    public static func draw(
        item: ScreenshotAnnotationItem,
        in context: CGContext,
        containerWidth: CGFloat,
        shadowEnabled: Bool = true
    ) {
        let strokeColor = cgColor(for: item.color)
        switch item.kind {
        case .rectangle(let rect, let lineWidth):
            let normalized = rect.standardized
            guard normalized.width >= 1, normalized.height >= 1 else { return }
            let path = CGPath(
                roundedRect: normalized,
                cornerWidth: 3,
                cornerHeight: 3,
                transform: nil
            )
            context.saveGState()
            if shadowEnabled {
                context.setShadow(
                    offset: CGSize(width: 0, height: -1),
                    blur: 2.5,
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35)
                )
            }
            context.setStrokeColor(strokeColor)
            context.setLineWidth(lineWidth)
            context.setLineJoin(.round)
            context.addPath(path)
            context.strokePath()
            context.restoreGState()

        case .arrow(let start, let end, let lineWidth):
            guard let path = arrowPath(from: start, to: end, lineWidth: lineWidth) else { return }
            context.saveGState()
            if shadowEnabled {
                context.setShadow(
                    offset: CGSize(width: 0, height: -1),
                    blur: 2.5,
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35)
                )
            }
            context.setFillColor(strokeColor)
            context.addPath(path)
            context.fillPath()
            context.restoreGState()

        case .text(let topLeft, let text, let fontSize):
            let trimmed = text.trimmingCharacters(in: .newlines)
            guard !trimmed.isEmpty else { return }
            let availableWidth = max(minimumBadgeWidth + textBadgePadding.width * 2, containerWidth - topLeft.x - 4)
            let metrics = textBadgeMetrics(text: text, fontSize: fontSize, maxWidth: availableWidth)
            let badgeRect = CGRect(
                x: topLeft.x,
                y: topLeft.y - metrics.badgeSize.height,
                width: metrics.badgeSize.width,
                height: metrics.badgeSize.height
            )
            let pillPath = CGPath(
                roundedRect: badgeRect,
                cornerWidth: textBadgeCornerRadius,
                cornerHeight: textBadgeCornerRadius,
                transform: nil
            )
            context.saveGState()
            if shadowEnabled {
                context.setShadow(
                    offset: CGSize(width: 0, height: -1),
                    blur: 3,
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45)
                )
            }
            context.setFillColor(textBadgeBackgroundColor)
            context.addPath(pillPath)
            context.fillPath()
            context.restoreGState()

            context.saveGState()
            let borderColor = strokeColor.copy(alpha: 0.88) ?? strokeColor
            context.setStrokeColor(borderColor)
            context.setLineWidth(textBadgeBorderWidth)
            context.addPath(pillPath)
            context.strokePath()

            let textRect = CGRect(
                x: badgeRect.minX + metrics.padding.width,
                y: badgeRect.minY + metrics.padding.height,
                width: metrics.textSize.width,
                height: metrics.textSize.height
            )
            let attrString = makeAttributedString(text: text, fontSize: fontSize, color: item.color)
            let framesetter = CTFramesetterCreateWithAttributedString(attrString)
            let framePath = CGPath(rect: textRect, transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), framePath, nil)
            context.textMatrix = .identity
            CTFrameDraw(frame, context)
            context.restoreGState()
        }
    }

    public static func render(
        annotations: [ScreenshotAnnotationItem],
        onto image: CGImage,
        selectionPointSize: CGSize
    ) -> CGImage {
        guard !annotations.isEmpty,
              image.width > 0,
              image.height > 0,
              selectionPointSize.width > 0,
              selectionPointSize.height > 0 else {
            return image
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return autoreleasepool {
            guard let context = CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return image
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))

            let scaleX = CGFloat(image.width) / selectionPointSize.width
            let scaleY = CGFloat(image.height) / selectionPointSize.height
            context.saveGState()
            context.scaleBy(x: scaleX, y: scaleY)
            draw(
                annotations: annotations,
                in: context,
                containerWidth: selectionPointSize.width,
                editingTextItemID: nil
            )
            context.restoreGState()
            return context.makeImage() ?? image
        }
    }

    private static func makeAttributedString(
        text: String,
        fontSize: CGFloat,
        color: ScreenshotAnnotationColor
    ) -> CFAttributedString {
        let font = textFont(size: fontSize)
        let foreground = cgColor(for: color)
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: foreground
        ]
        return CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)
    }
}
