import CoreGraphics
import Foundation

enum CGImageUtilities {
    private static let grayColorSpace = CGColorSpaceCreateDeviceGray()
    private static let rgbColorSpace = CGColorSpaceCreateDeviceRGB()

    static func downsample(_ image: CGImage, maximumDimension: Int) -> CGImage? {
        let maximum = max(1, maximumDimension)
        let current = max(image.width, image.height)
        guard current > maximum else { return image }
        let scale = Double(maximum) / Double(current)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        return autoreleasepool {
            guard let context = rgbaContext(width: width, height: height) else { return nil }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return context.makeImage()
        }
    }

    static func grayscaleBytes(_ image: CGImage, side: Int = 32) -> [UInt8] {
        let dimension = max(1, side)
        guard let context = CGContext(
            data: nil,
            width: dimension,
            height: dimension,
            bitsPerComponent: 8,
            bytesPerRow: dimension,
            space: grayColorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return [] }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: dimension, height: dimension))
        return withExtendedLifetime(context) {
            guard let data = context.data, context.bytesPerRow >= dimension else { return [] }
            let rowStride = context.bytesPerRow
            let raw = data.assumingMemoryBound(to: UInt8.self)
            if rowStride == dimension {
                return Array(UnsafeBufferPointer(start: raw, count: dimension * dimension))
            }
            var result = [UInt8]()
            result.reserveCapacity(dimension * dimension)
            for row in 0..<dimension {
                result.append(contentsOf: UnsafeBufferPointer(start: raw.advanced(by: row * rowStride), count: dimension))
            }
            return result
        }
    }

    static func fingerprint(_ image: CGImage) -> ImageFingerprint {
        let dimension = 32
        var hash: UInt64 = 14_695_981_039_346_656_037
        autoreleasepool {
            guard let context = CGContext(
                data: nil,
                width: dimension,
                height: dimension,
                bitsPerComponent: 8,
                bytesPerRow: dimension,
                space: grayColorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: dimension, height: dimension))
            withExtendedLifetime(context) {
                guard let data = context.data, context.bytesPerRow >= dimension else { return }
                let rowStride = context.bytesPerRow
                let raw = data.assumingMemoryBound(to: UInt8.self)
                for row in 0..<dimension {
                    let rowPtr = raw.advanced(by: row * rowStride)
                    for col in 0..<dimension {
                        hash ^= UInt64(rowPtr[col])
                        hash &*= 1_099_511_628_211
                    }
                }
            }
        }
        return ImageFingerprint(value: hash)
    }

    static func crop(_ image: CGImage, rectInLowerLeftPixels rect: CGRect) -> CGImage? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clipped = rect.integral.intersection(bounds)
        guard !clipped.isNull, !clipped.isEmpty else { return nil }
        let topLeft = CGRect(
            x: clipped.minX,
            y: CGFloat(image.height) - clipped.maxY,
            width: clipped.width,
            height: clipped.height
        ).integral
        return image.cropping(to: topLeft)
    }

    static func normalizedSRGB(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? rgbColorSpace
        return autoreleasepool {
            guard let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return context.makeImage()
        }
    }

    static func paddedForOCR(
        _ image: CGImage,
        padding: Int = 24,
        minimumTargetLongEdge: Int = 900
    ) -> CGImage? {
        paddedForOCRWithLayout(
            image,
            padding: padding,
            minimumTargetLongEdge: minimumTargetLongEdge
        )?.image
    }

    static func paddedForOCRWithLayout(
        _ image: CGImage,
        padding: Int = 24,
        minimumTargetLongEdge: Int = 900
    ) -> (image: CGImage, contentNormalizedRect: CGRect)? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let safePadding = max(0, padding)
        let longEdge = max(width, height)
        let scale = longEdge < minimumTargetLongEdge
            ? min(2.0, Double(minimumTargetLongEdge) / Double(max(1, longEdge)))
            : 1.0
        let contentW = max(1, Int((Double(width) * scale).rounded()))
        let contentH = max(1, Int((Double(height) * scale).rounded()))
        let totalW = contentW + safePadding * 2
        let totalH = contentH + safePadding * 2
        let cornerSamples = grayscaleBytes(image, side: 4)
        let isDarkBackground: Bool
        if cornerSamples.count >= 16 {
            let cornerAvg = (Int(cornerSamples[0]) + Int(cornerSamples[3]) + Int(cornerSamples[12]) + Int(cornerSamples[15])) / 4
            isDarkBackground = cornerAvg < 128
        } else {
            isDarkBackground = false
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? rgbColorSpace
        let rendered: CGImage? = autoreleasepool {
            guard let context = CGContext(
                data: nil,
                width: totalW,
                height: totalH,
                bitsPerComponent: 8,
                bytesPerRow: totalW * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            if isDarkBackground {
                context.setFillColor(red: 0.06, green: 0.06, blue: 0.06, alpha: 1.0)
            } else {
                context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            }
            context.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: safePadding, y: safePadding, width: contentW, height: contentH))
            return context.makeImage()
        }
        guard let rendered else { return nil }
        let contentRect = CGRect(
            x: Double(safePadding) / Double(totalW),
            y: Double(safePadding) / Double(totalH),
            width: Double(contentW) / Double(totalW),
            height: Double(contentH) / Double(totalH)
        )
        return (rendered, contentRect)
    }

    private static func rgbaContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: rgbColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }
}
