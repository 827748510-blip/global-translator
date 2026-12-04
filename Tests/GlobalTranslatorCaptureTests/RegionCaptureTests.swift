import CoreGraphics
import Foundation
import Testing
@testable import GlobalTranslatorCapture

struct RegionCaptureTests {
    @Test
    func retinaHalfScreenKeepsBufferUncropped() throws {
        let screen = CGRect(x: 0, y: 0, width: 1_000, height: 800)
        let half = CGRect(x: 0, y: 0, width: 500, height: 800)
        let image = try #require(makeTestImage(width: 1_000, height: 1_600))
        let result = RegionCaptureFallback.croppedIfFullDisplay(
            image,
            selection: half,
            screenFrame: screen,
            scale: 2
        )
        #expect(result.width == 1_000)
        #expect(result.height == 1_600)
    }

    @Test
    func retinaFullDisplayBufferIsCroppedToSelection() throws {
        let screen = CGRect(x: 0, y: 0, width: 1_000, height: 800)
        let half = CGRect(x: 0, y: 0, width: 500, height: 800)
        let image = try #require(makeTestImage(width: 2_000, height: 1_600))
        let result = RegionCaptureFallback.croppedIfFullDisplay(
            image,
            selection: half,
            screenFrame: screen,
            scale: 2
        )
        #expect(result.width == 1_000)
        #expect(result.height == 1_600)
    }

    @Test
    func retinaFullDisplayBufferCropsOffsetSelectionInPixels() throws {
        let screen = CGRect(x: 0, y: 0, width: 1_000, height: 800)
        let selection = CGRect(x: 100, y: 200, width: 80, height: 40)
        let image = try #require(makeTestImage(width: 2_000, height: 1_600))
        let result = RegionCaptureFallback.croppedIfFullDisplay(
            image,
            selection: selection,
            screenFrame: screen,
            scale: 2
        )
        #expect(result.width == 160)
        #expect(result.height == 80)
    }

    @Test
    func oneXFullDisplayFallbackStillCrops() throws {
        let screen = CGRect(x: 0, y: 0, width: 1_000, height: 800)
        let half = CGRect(x: 0, y: 0, width: 500, height: 800)
        let region = try #require(makeTestImage(width: 500, height: 800))
        let kept = RegionCaptureFallback.croppedIfFullDisplay(
            region,
            selection: half,
            screenFrame: screen,
            scale: 1
        )
        #expect(kept.width == 500)
        #expect(kept.height == 800)

        let full = try #require(makeTestImage(width: 1_000, height: 800))
        let cropped = RegionCaptureFallback.croppedIfFullDisplay(
            full,
            selection: half,
            screenFrame: screen,
            scale: 1
        )
        #expect(cropped.width == 500)
        #expect(cropped.height == 800)
    }

    @Test
    func windowDetectorFiltersSelfHiddenTinyAndSystemWindowsPreservingOrder() {
        let primaryFrame = CGRect(x: 0, y: 0, width: 1_920, height: 1_080)
        let rawWindows: [[String: Any]] = [
            [
                kCGWindowOwnerPID as String: 999,
                kCGWindowOwnerName as String: "Global Translator",
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 1,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 800, height: 600).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: 100,
                kCGWindowOwnerName as String: "Dock",
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 2,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 0, y: 1000, width: 1920, height: 80).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: 200,
                kCGWindowOwnerName as String: "Safari",
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 3,
                kCGWindowAlpha as String: 0.0,
                kCGWindowBounds as String: CGRect(x: 50, y: 50, width: 400, height: 300).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: 201,
                kCGWindowOwnerName as String: "Tiny",
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 4,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 50, y: 50, width: 20, height: 20).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: 301,
                kCGWindowOwnerName as String: "Terminal",
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 10,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 100, y: 80, width: 700, height: 500).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: 302,
                kCGWindowOwnerName as String: "Finder",
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 11,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 200, y: 100, width: 900, height: 600).dictionaryRepresentation
            ]
        ]

        let candidates = ScreenshotWindowDetector.parseWindowList(
            rawWindows,
            excludingPID: 999,
            primaryDisplayFrame: primaryFrame,
            bundleIdentifierForPID: { _ in nil }
        )
        #expect(candidates.map(\.windowID) == [10, 11])
        // Quartz top=80, height=500 on 1080 height -> AppKit lower-left y = 1080 - 580 = 500
        #expect(candidates[0].frame == CGRect(x: 100, y: 500, width: 700, height: 500))
    }

    @Test
    func windowDetectorIncludesFloatingModalAndPopupSecondaryWindowsWhileFilteringLocalizedSystemHosts() {
        let primaryFrame = CGRect(x: 0, y: 0, width: 1_920, height: 1_080)
        let rawWindows: [[String: Any]] = [
            // Localized macOS hosts must be excluded.
            [
                kCGWindowOwnerPID as String: 100,
                kCGWindowOwnerName as String: "通知中心",
                kCGWindowLayer as String: 23,
                kCGWindowNumber as String: 1,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 1920, height: 1080).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: 101,
                kCGWindowOwnerName as String: "DockHost",
                kCGWindowLayer as String: 20,
                kCGWindowNumber as String: 2,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 1920, height: 1080).dictionaryRepresentation
            ],
            // Unnamed full-screen floating overlay host should be skipped.
            [
                kCGWindowOwnerPID as String: 200,
                kCGWindowOwnerName as String: "SomeOverlay",
                kCGWindowLayer as String: 3,
                kCGWindowNumber as String: 3,
                kCGWindowAlpha as String: 1.0,
                kCGWindowName as String: "",
                kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 1920, height: 1080).dictionaryRepresentation
            ],
            // Desktop widget negative layer should be excluded.
            [
                kCGWindowOwnerPID as String: 201,
                kCGWindowOwnerName as String: "Widget",
                kCGWindowLayer as String: -2147483601,
                kCGWindowNumber as String: 4,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 100, y: 100, width: 300, height: 200).dictionaryRepresentation
            ],
            // Secondary popups: dropdown menu (101), status popover (25), modal dialog (8), floating extension popup (3).
            [
                kCGWindowOwnerPID as String: 301,
                kCGWindowOwnerName as String: "Google Chrome",
                kCGWindowLayer as String: 101,
                kCGWindowNumber as String: 10,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 1400, y: 90, width: 320, height: 420).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: 302,
                kCGWindowOwnerName as String: "Raycast",
                kCGWindowLayer as String: 25,
                kCGWindowNumber as String: 11,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 600, y: 200, width: 480, height: 320).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: 303,
                kCGWindowOwnerName as String: "Finder",
                kCGWindowLayer as String: 8,
                kCGWindowNumber as String: 12,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 500, y: 220, width: 420, height: 240).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: 304,
                kCGWindowOwnerName as String: "Google Chrome",
                kCGWindowLayer as String: 3,
                kCGWindowNumber as String: 13,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 1200, y: 120, width: 360, height: 480).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: 304,
                kCGWindowOwnerName as String: "Google Chrome",
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 14,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: 100, y: 50, width: 1600, height: 950).dictionaryRepresentation
            ]
        ]

        let candidates = ScreenshotWindowDetector.parseWindowList(
            rawWindows,
            excludingPID: 999,
            primaryDisplayFrame: primaryFrame,
            bundleIdentifierForPID: { pid in
                pid == 101 ? "com.apple.dock" : "com.google.Chrome"
            }
        )
        #expect(candidates.map(\.windowID) == [10, 11, 12, 13, 14])
    }

    @Test
    func cropFromFrozenDisplaysCropsMatchingDisplayAtRetinaScale() throws {
        let width = 400
        let height = 200
        let space = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            // Bottom-left quadrant (AppKit x: 0..<100pt, y: 0..<50pt -> pixels 0..<200, 0..<100) in bright green.
            ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
            return true
        }
        try #require(ok)
        let ctx = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let fullImage = try #require(ctx.makeImage())
        let snapshot = FrozenDisplaySnapshot(
            displayID: 1,
            screenFrame: CGRect(x: 1_920, y: 0, width: 200, height: 100),
            scale: 2,
            image: fullImage
        )

        let cropSelection = CGRect(x: 1_920, y: 0, width: 100, height: 50)
        let cropped = try #require(RegionCaptureFallback.cropFromFrozenDisplays([snapshot], rect: cropSelection))
        #expect(cropped.width == 200)
        #expect(cropped.height == 100)

        var outPixels = [UInt8](repeating: 0, count: cropped.width * cropped.height * 4)
        let copied = outPixels.withUnsafeMutableBytes { buf -> Bool in
            guard let outCtx = CGContext(
                data: buf.baseAddress,
                width: cropped.width,
                height: cropped.height,
                bitsPerComponent: 8,
                bytesPerRow: cropped.width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            outCtx.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
            return true
        }
        try #require(copied)
        let centerIdx = (50 * cropped.width + 100) * 4
        #expect(outPixels[centerIdx + 1] > 200)
        #expect(outPixels[centerIdx] < 30 && outPixels[centerIdx + 2] < 30)
    }
}
