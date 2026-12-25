import AppKit
import CoreGraphics
import CoreText
import Foundation
import os

public struct ScreenshotTranslatedBlock: Equatable, Sendable {
    /// Normalized lower-left `[0, 1] x [0, 1]` bounding box in image coordinates.
    public let boundingBox: CGRect
    public let originalText: String
    public let translatedText: String
    public let lineCount: Int

    public init(
        boundingBox: CGRect,
        originalText: String,
        translatedText: String,
        lineCount: Int = 1
    ) {
        self.boundingBox = boundingBox
        self.originalText = originalText
        self.translatedText = translatedText
        self.lineCount = max(1, lineCount)
    }
}

/// Renders translated text directly over the source image's text regions by
/// sampling the local perimeter background color (median RGB), choosing a
/// high-contrast foreground color (preserving colored headings/links when
/// WCAG contrast >= 4.5), erasing with a crisp solid rounded patch, and
/// binary-searching CoreText font size to fit cleanly.
public enum ScreenshotTranslatedImageRenderer {
    private struct RGB: Sendable {
        let r: Double
        let g: Double
        let b: Double

        var cgColor: CGColor {
            CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        }

        var relativeLuminance: Double {
            func linearize(_ c: Double) -> Double {
                c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
        }

        func distance(to other: RGB) -> Double {
            let dr = r - other.r
            let dg = g - other.g
            let db = b - other.b
            return sqrt(dr * dr + dg * dg + db * db)
        }

        func contrastRatio(with other: RGB) -> Double {
            let l1 = max(relativeLuminance, other.relativeLuminance)
            let l2 = min(relativeLuminance, other.relativeLuminance)
            return (l1 + 0.05) / (l2 + 0.05)
        }
    }

    private struct FontCacheBox: @unchecked Sendable {
        var fonts: [Int: CTFont] = [:]
    }

    private struct SendableFont: @unchecked Sendable {
        let value: CTFont
    }

    private static let fontCache = OSAllocatedUnfairLock(initialState: FontCacheBox())

    public static func render(
        blocks: [ScreenshotTranslatedBlock],
        onto image: CGImage
    ) -> CGImage {
        let width = image.width
        let height = image.height
        guard !blocks.isEmpty, width > 0, height > 0 else { return image }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bytesPerRow = width * 4
        var sourcePixels = [UInt8](repeating: 0, count: bytesPerRow * height)

        return autoreleasepool {
            guard let context = sourcePixels.withUnsafeMutableBytes({ buffer -> CGContext? in
                guard let base = buffer.baseAddress else { return nil }
                return CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            }) else {
                return image
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

            // Snapshot original pixels so adjacent patches never corrupt each other's color sampling.
            let originalSnapshot = sourcePixels

            // Now draw into a fresh output context backed by `sourcePixels` (same dimensions/layout).
            let outputBytes = sourcePixels
            var mutableOutput = outputBytes
            let rendered: CGImage? = mutableOutput.withUnsafeMutableBytes { outBuffer -> CGImage? in
                guard let base = outBuffer.baseAddress,
                      let outContext = CGContext(
                        data: base,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: bytesPerRow,
                        space: colorSpace,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                      ) else {
                    return nil
                }
                outContext.setShouldAntialias(true)
                outContext.setAllowsAntialiasing(true)
                outContext.setAllowsFontSmoothing(true)
                outContext.setShouldSmoothFonts(true)

                let imgBounds = CGRect(x: 0, y: 0, width: width, height: height)
                for block in blocks {
                    let translated = block.translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let original = block.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !translated.isEmpty, translated != original else { continue }

                    let norm = block.boundingBox.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                    guard !norm.isNull, !norm.isEmpty else { continue }

                    let rawBox = CGRect(
                        x: norm.minX * CGFloat(width),
                        y: norm.minY * CGFloat(height),
                        width: norm.width * CGFloat(width),
                        height: norm.height * CGFloat(height)
                    ).intersection(imgBounds)
                    guard !rawBox.isNull, rawBox.width >= 4, rawBox.height >= 4 else { continue }

                    let bg = sampleBackgroundColor(
                        around: rawBox,
                        pixels: originalSnapshot,
                        imageWidth: width,
                        imageHeight: height,
                        bytesPerRow: bytesPerRow
                    )
                    let fg = sampleForegroundColor(
                        inside: rawBox,
                        background: bg,
                        pixels: originalSnapshot,
                        imageWidth: width,
                        imageHeight: height,
                        bytesPerRow: bytesPerRow
                    )

                    let padX = max(2, min(6, rawBox.height * 0.12))
                    let padY = max(2, min(5, rawBox.height * 0.10))
                    let patchRect = rawBox.insetBy(dx: -padX, dy: -padY).intersection(imgBounds)
                    guard !patchRect.isNull, patchRect.width >= 4, patchRect.height >= 4 else { continue }

                    let cornerRadius = min(6, patchRect.height * 0.18)
                    let pill = CGPath(
                        roundedRect: patchRect,
                        cornerWidth: cornerRadius,
                        cornerHeight: cornerRadius,
                        transform: nil
                    )
                    outContext.saveGState()
                    outContext.setFillColor(bg.cgColor)
                    outContext.addPath(pill)
                    outContext.fillPath()
                    outContext.restoreGState()

                    drawFittedText(
                        translated,
                        in: patchRect,
                        originalBoxHeight: rawBox.height,
                        lineCount: block.lineCount,
                        foreground: fg.cgColor,
                        context: outContext
                    )
                }
                return outContext.makeImage()
            }
            return rendered ?? image
        }
    }

    private static func sampleBackgroundColor(
        around rect: CGRect,
        pixels: [UInt8],
        imageWidth: Int,
        imageHeight: Int,
        bytesPerRow: Int
    ) -> RGB {
        let minX = max(0, Int(floor(rect.minX)))
        let maxX = min(imageWidth - 1, Int(ceil(rect.maxX)))
        let minY = max(0, Int(floor(rect.minY)))
        let maxY = min(imageHeight - 1, Int(ceil(rect.maxY)))

        let outerMinX = max(0, minX - 3)
        let outerMaxX = min(imageWidth - 1, maxX + 3)
        let outerMinY = max(0, minY - 3)
        let outerMaxY = min(imageHeight - 1, maxY + 3)

        let stepX = max(1, (outerMaxX - outerMinX) / 24)
        let stepY = max(1, (outerMaxY - outerMinY) / 16)

        var samples: [RGB] = []
        samples.reserveCapacity(128)

        // Note: `pixels` buffer is top-left row order matching CoreGraphics bitmap memory layout.
        func appendPixel(x: Int, lowerLeftY y: Int) {
            let row = (imageHeight - 1) - y
            guard row >= 0, row < imageHeight, x >= 0, x < imageWidth else { return }
            let idx = row * bytesPerRow + x * 4
            guard idx + 3 < pixels.count else { return }
            let alpha = Double(pixels[idx + 3]) / 255.0
            guard alpha > 0.1 else {
                samples.append(RGB(r: 1, g: 1, b: 1))
                return
            }
            samples.append(RGB(
                r: min(1, Double(pixels[idx]) / (255.0 * alpha)),
                g: min(1, Double(pixels[idx + 1]) / (255.0 * alpha)),
                b: min(1, Double(pixels[idx + 2]) / (255.0 * alpha))
            ))
        }

        // Top and bottom perimeter bands (2-3 px outside).
        for yOffset in [outerMinY, max(0, minY - 2), min(imageHeight - 1, maxY + 2), outerMaxY] {
            var x = outerMinX
            while x <= outerMaxX {
                appendPixel(x: x, lowerLeftY: yOffset)
                x += stepX
            }
        }
        // Left and right perimeter bands.
        for xOffset in [outerMinX, max(0, minX - 2), min(imageWidth - 1, maxX + 2), outerMaxX] {
            var y = outerMinY
            while y <= outerMaxY {
                appendPixel(x: xOffset, lowerLeftY: y)
                y += stepY
            }
        }

        return medianColor(samples) ?? RGB(r: 1, g: 1, b: 1)
    }

    private static func sampleForegroundColor(
        inside rect: CGRect,
        background: RGB,
        pixels: [UInt8],
        imageWidth: Int,
        imageHeight: Int,
        bytesPerRow: Int
    ) -> RGB {
        let minX = max(0, Int(floor(rect.minX)))
        let maxX = min(imageWidth - 1, Int(ceil(rect.maxX)))
        let minY = max(0, Int(floor(rect.minY)))
        let maxY = min(imageHeight - 1, Int(ceil(rect.maxY)))

        let stepX = max(1, (maxX - minX) / 28)
        let stepY = max(1, (maxY - minY) / 18)

        var inkCandidates: [(color: RGB, distance: Double)] = []
        var y = minY
        while y <= maxY {
            let row = (imageHeight - 1) - y
            if row >= 0, row < imageHeight {
                var x = minX
                while x <= maxX {
                    let idx = row * bytesPerRow + x * 4
                    if idx + 3 < pixels.count {
                        let alpha = Double(pixels[idx + 3]) / 255.0
                        if alpha > 0.25 {
                            let c = RGB(
                                r: min(1, Double(pixels[idx]) / (255.0 * alpha)),
                                g: min(1, Double(pixels[idx + 1]) / (255.0 * alpha)),
                                b: min(1, Double(pixels[idx + 2]) / (255.0 * alpha))
                            )
                            let d = c.distance(to: background)
                            if d > 0.25 {
                                inkCandidates.append((c, d))
                            }
                        }
                    }
                    x += stepX
                }
            }
            y += stepY
        }

        if inkCandidates.count >= 6 {
            let sortedByContrast = inkCandidates.sorted { $0.distance > $1.distance }
            let topSliceCount = max(6, sortedByContrast.count / 3)
            let topColors = sortedByContrast.prefix(topSliceCount).map(\.color)
            if let sampledInk = medianColor(topColors), sampledInk.contrastRatio(with: background) >= 4.5 {
                return sampledInk
            }
        }
        return background.relativeLuminance >= 0.45
            ? RGB(r: 0.09, g: 0.09, b: 0.11)
            : RGB(r: 0.96, g: 0.96, b: 0.98)
    }

    private static func medianColor(_ samples: [RGB]) -> RGB? {
        guard !samples.isEmpty else { return nil }
        let rs = samples.map(\.r).sorted()
        let gs = samples.map(\.g).sorted()
        let bs = samples.map(\.b).sorted()
        let mid = samples.count / 2
        return RGB(r: rs[mid], g: gs[mid], b: bs[mid])
    }

    private static func drawFittedText(
        _ text: String,
        in patchRect: CGRect,
        originalBoxHeight: CGFloat,
        lineCount: Int,
        foreground: CGColor,
        context: CGContext
    ) {
        let innerPadX = max(2, min(6, patchRect.height * 0.08))
        let innerPadY = max(1, min(4, patchRect.height * 0.06))
        let textBounds = patchRect.insetBy(dx: innerPadX, dy: innerPadY)
        guard textBounds.width >= 4, textBounds.height >= 4 else { return }

        let lineHeightEstimate = originalBoxHeight / CGFloat(max(1, lineCount))
        let maxFontSize = max(12, min(lineHeightEstimate * 0.82, textBounds.height * 0.88, 120))
        let minFontSize = min(maxFontSize, max(9, lineHeightEstimate * 0.38))

        let chosenFontSize: CGFloat
        let chosenAttr: CFAttributedString
        let chosenSuggested: CGSize

        func measure(size: CGFloat) -> (attr: CFAttributedString, suggested: CGSize) {
            let attr = makeAttributedString(text: text, fontSize: size, color: foreground)
            let framesetter = CTFramesetterCreateWithAttributedString(attr)
            var fitRange = CFRange(location: 0, length: 0)
            let constraint = CGSize(width: textBounds.width, height: .greatestFiniteMagnitude)
            let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRange(location: 0, length: 0),
                nil,
                constraint,
                &fitRange
            )
            return (attr, suggested)
        }

        let initial = measure(size: maxFontSize)
        if initial.suggested.height <= textBounds.height + 1 && initial.suggested.width <= textBounds.width + 1 {
            chosenFontSize = maxFontSize
            chosenAttr = initial.attr
            chosenSuggested = initial.suggested
        } else {
            var low = minFontSize
            var high = maxFontSize
            var bestSize = minFontSize
            var best = measure(size: minFontSize)
            for _ in 0..<6 {
                let mid = (low + high) * 0.5
                let candidate = measure(size: mid)
                if candidate.suggested.height <= textBounds.height + 1 && candidate.suggested.width <= textBounds.width + 1 {
                    bestSize = mid
                    best = candidate
                    low = mid
                } else {
                    high = mid
                }
            }
            chosenFontSize = bestSize
            chosenAttr = best.attr
            chosenSuggested = best.suggested
        }

        _ = chosenFontSize
        let drawHeight = min(textBounds.height, max(1, ceil(chosenSuggested.height)))
        let originY = textBounds.midY - drawHeight * 0.5
        let frameRect = CGRect(
            x: textBounds.minX,
            y: originY,
            width: textBounds.width,
            height: drawHeight
        )
        let framesetter = CTFramesetterCreateWithAttributedString(chosenAttr)
        let path = CGPath(rect: frameRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        context.saveGState()
        context.clip(to: patchRect)
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    private static func makeAttributedString(
        text: String,
        fontSize: CGFloat,
        color: CGColor
    ) -> CFAttributedString {
        let clamped = max(8, fontSize)
        let key = Int((clamped * 2).rounded())
        let font = fontCache.withLock { box -> SendableFont in
            if let cached = box.fonts[key] {
                return SendableFont(value: cached)
            }
            let created = CTFontCreateUIFontForLanguage(.system, clamped, nil)
                ?? CTFontCreateWithName("PingFangSC-Regular" as CFString, clamped, nil)
            if box.fonts.count >= 64 {
                box.fonts.removeAll(keepingCapacity: true)
            }
            box.fonts[key] = created
            return SendableFont(value: created)
        }.value
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .natural
        paragraph.lineSpacing = 1
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
            kCTParagraphStyleAttributeName: paragraph
        ]
        return CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)
    }
}
