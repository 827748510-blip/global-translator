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
            primaryDisplayFrame: primaryFrame
        )
        #expect(candidates.map(\.windowID) == [10, 11])
        // Quartz top=80, height=500 on 1080 height -> AppKit lower-left y = 1080 - 580 = 500
        #expect(candidates[0].frame == CGRect(x: 100, y: 500, width: 700, height: 500))
    }
}
