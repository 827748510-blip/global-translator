import Foundation
import AppKit
import Testing
@testable import GlobalTranslatorUI
import GlobalTranslatorCore
import GlobalTranslatorEngine

private func makeRegion(
    frame: CGRect,
    text: String = "source",
    revision: UInt64 = 1
) -> TextRegion {
    TextRegion(
        id: UUID(),
        sourceText: text,
        screenFrame: frame,
        confidence: 1,
        source: .accessibility,
        windowRevision: revision
    )
}

struct OverlayLayoutTests {
    private let primaryVisible = CGRect(x: 0, y: 0, width: 1440, height: 875)

    @Test
    func coverPatchContainsOriginalRegion() {
        let original = CGRect(x: 100, y: 300, width: 200, height: 20)
        let content = CGSize(width: 260, height: 40)
        let frame = OverlayLayout.placementFrame(
            originalFrame: original,
            contentSize: content,
            screenVisibleFrame: primaryVisible
        )
        #expect(frame.contains(original))
        #expect(frame.minX == original.minX - GTOverlayMetrics.coverPadding)
        #expect(frame.minY == original.minY - GTOverlayMetrics.coverPadding)
        #expect(frame.size == content)
    }

    @Test
    func coverPatchUsesOriginalSizeWhenTranslationIsNarrower() {
        let original = CGRect(x: 100, y: 300, width: 200, height: 20)
        let content = CGSize(width: 120, height: 16)
        let frame = OverlayLayout.placementFrame(
            originalFrame: original,
            contentSize: content,
            screenVisibleFrame: primaryVisible
        )
        #expect(frame.contains(original))
        #expect(frame.width == original.width + GTOverlayMetrics.coverPadding * 2)
        #expect(frame.height == original.height + GTOverlayMetrics.coverPadding * 2)
    }

    @Test
    func coverPatchStaysInsideTopEdge() {
        let original = CGRect(x: 100, y: 840, width: 200, height: 20)
        let content = CGSize(width: 260, height: 40)
        let frame = OverlayLayout.placementFrame(
            originalFrame: original,
            contentSize: content,
            screenVisibleFrame: primaryVisible
        )
        #expect(frame.maxY <= primaryVisible.maxY)
        #expect(frame.contains(original))
    }

    @Test
    func clampsHorizontallyToRightEdge() {
        let original = CGRect(x: 1400, y: 300, width: 200, height: 20)
        let content = CGSize(width: 260, height: 40)
        let frame = OverlayLayout.placementFrame(
            originalFrame: original,
            contentSize: content,
            screenVisibleFrame: primaryVisible
        )
        #expect(frame.maxX <= primaryVisible.maxX)
        #expect(frame.maxX == primaryVisible.maxX)
    }

    @Test
    func clampsIntoNegativeCoordinateSecondaryScreen() {
        let secondaryVisible = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
        let original = CGRect(x: -1935, y: 400, width: 100, height: 20)
        let content = CGSize(width: 260, height: 40)
        let frame = OverlayLayout.placementFrame(
            originalFrame: original,
            contentSize: content,
            screenVisibleFrame: secondaryVisible
        )
        #expect(frame.minX >= secondaryVisible.minX)
        #expect(frame.minX == secondaryVisible.minX)
        #expect(frame.maxX <= secondaryVisible.maxX)
        #expect(frame.maxY <= secondaryVisible.maxY)
    }

    @Test
    func clampsCoverPatchVerticallyInsideVisibleFrame() {
        let visible = CGRect(x: 0, y: 0, width: 800, height: 100)
        let original = CGRect(x: 10, y: 40, width: 200, height: 20)
        let content = CGSize(width: 260, height: 90)
        let frame = OverlayLayout.placementFrame(
            originalFrame: original,
            contentSize: content,
            screenVisibleFrame: visible
        )
        #expect(frame.minY >= visible.minY)
        #expect(frame.maxY <= visible.maxY)
        #expect(frame.contains(original))
    }

    @Test
    func estimatedTextSizeCapsWidthAndLineCountForLongCJK() {
        let longText = String(repeating: "这是一段很长的中文翻译文本，", count: 30)
        let size = OverlayLayout.estimatedTextSize(
            for: longText,
            maxWidth: GTOverlayMetrics.maxTextWidth,
            maxLines: GTOverlayMetrics.maxLines
        )
        #expect(size.width <= GTOverlayMetrics.maxTextWidth)
        let lineHeight = OverlayLayout.estimatedLineHeight
        #expect(size.height <= lineHeight * CGFloat(GTOverlayMetrics.maxLines) + 0.5)
        #expect(size.height > lineHeight * 1.5)
    }

    @Test
    func estimatedTextSizeFitsShortTextOnOneLine() {
        let size = OverlayLayout.estimatedTextSize(
            for: "你好",
            maxWidth: GTOverlayMetrics.maxTextWidth,
            maxLines: GTOverlayMetrics.maxLines
        )
        #expect(size.width < GTOverlayMetrics.maxTextWidth)
        #expect(size.height <= OverlayLayout.estimatedLineHeight + 0.5)
    }
}

@MainActor
@Suite(.serialized)
struct OverlayPanelControllerTests {
    private let visibleFrames = [CGRect(x: 0, y: 0, width: 1440, height: 875)]

    @Test
    func panelUsesClickThroughNonactivatingBorderlessPolicy() {
        let panel = OverlayPanel(contentRect: CGRect(x: 0, y: 0, width: 100, height: 40))
        #expect(panel.ignoresMouseEvents)
        #expect(!panel.isOpaque)
        #expect(panel.backgroundColor == .clear)
        #expect(!panel.hasShadow)
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(panel.level == .floating)
        #expect(panel.level.rawValue < NSWindow.Level.statusBar.rawValue)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.collectionBehavior.contains(.ignoresCycle))
    }

    @Test
    func hoverRaisesOnlyTheTargetBubbleWithoutChangingClickThroughPolicy() {
        let controller = OverlayPanelController(visibleFramesProvider: { self.visibleFrames })
        let first = makeRegion(frame: CGRect(x: 100, y: 300, width: 200, height: 20))
        let second = makeRegion(frame: CGRect(x: 700, y: 300, width: 200, height: 20))
        controller.update(translations: [RenderedTranslation(region: first, text: "悬停译文"),
                                          RenderedTranslation(region: second, text: "另一条译文")], revision: 1)
        controller.updateHover(at: CGPoint(x: 150, y: 310))
        #expect(controller.panelLevel(for: first.id) == .screenSaver)
        #expect(controller.panelLevel(for: second.id) == .floating)
        controller.updateHover(at: CGPoint(x: 150, y: 335))
        #expect(controller.panelLevel(for: first.id) == .floating)
        controller.updateHover(at: CGPoint(x: 150, y: 305))
        #expect(controller.panelLevel(for: first.id) == .screenSaver)
        controller.updateHover(at: CGPoint(x: 1200, y: 700))
        #expect(controller.panelLevel(for: first.id) == .floating)
        controller.hideAll()
        controller.updateHover(at: CGPoint(x: 150, y: 310))
        #expect(controller.panelCount == 0)
    }

    @Test
    func updateCreatesPanelsAndHideAllRemovesThemImmediately() {
        let controller = OverlayPanelController(visibleFramesProvider: { self.visibleFrames })
        let region = makeRegion(frame: CGRect(x: 100, y: 300, width: 200, height: 20))
        controller.update(translations: [RenderedTranslation(region: region, text: "你好")], revision: 2)
        #expect(controller.panelCount == 1)
        #expect(controller.currentRevision == 2)
        controller.hideAll()
        #expect(controller.panelCount == 0)
    }

    @Test
    func staleRevisionsNeverUpdatePanels() {
        let controller = OverlayPanelController(visibleFramesProvider: { self.visibleFrames })
        let region = makeRegion(frame: CGRect(x: 100, y: 300, width: 200, height: 20))
        controller.update(translations: [RenderedTranslation(region: region, text: "新")], revision: 5)
        #expect(controller.panelCount == 1)
        controller.update(translations: [], revision: 4)
        #expect(controller.panelCount == 1)
        #expect(controller.currentRevision == 5)
        controller.update(translations: [], revision: 6)
        #expect(controller.panelCount == 0)
    }

    @Test
    func existingPanelUpdatesRootContentWhenSameRegionReceivesNewText() {
        let controller = OverlayPanelController(visibleFramesProvider: { self.visibleFrames })
        let region = makeRegion(frame: CGRect(x: 100, y: 300, width: 200, height: 20))
        controller.update(translations: [RenderedTranslation(region: region, text: "旧文本")], revision: 1)
        #expect(controller.panelCount == 1)
        #expect(controller.panelText(for: region.id) == "旧文本")
        controller.update(translations: [RenderedTranslation(region: region, text: "新文本")], revision: 2)
        #expect(controller.panelCount == 1)
        #expect(controller.panelText(for: region.id) == "新文本")
    }

    @Test
    func hideAllInvalidatesInFlightRevisionsButAllowsNewerCapture() {
        let controller = OverlayPanelController(visibleFramesProvider: { self.visibleFrames })
        let region = makeRegion(frame: CGRect(x: 100, y: 300, width: 200, height: 20))
        controller.update(translations: [RenderedTranslation(region: region, text: "甲")], revision: 5)
        #expect(controller.panelCount == 1)
        controller.hideAll()
        #expect(controller.panelCount == 0)
        // An in-flight update carrying the pre-hide (equal) revision is blocked.
        controller.update(translations: [RenderedTranslation(region: region, text: "甲")], revision: 5)
        #expect(controller.panelCount == 0)
        // Older revisions stay blocked too.
        controller.update(translations: [RenderedTranslation(region: region, text: "甲")], revision: 4)
        #expect(controller.panelCount == 0)
        // A genuinely newer capture is allowed again.
        controller.update(translations: [RenderedTranslation(region: region, text: "乙")], revision: 6)
        #expect(controller.panelCount == 1)
        #expect(controller.panelText(for: region.id) == "乙")
    }

    @Test
    func repeatedHidesBeforeFirstCaptureDoNotOutrunWindowRevision() {
        let controller = OverlayPanelController(visibleFramesProvider: { self.visibleFrames })
        let region = makeRegion(frame: CGRect(x: 100, y: 300, width: 200, height: 20))

        controller.hideAll()
        controller.hideAll()
        controller.update(translations: [RenderedTranslation(region: region, text: "首个结果")], revision: 1)

        #expect(controller.panelCount == 1)
        #expect(controller.currentRevision == 1)
    }

    @Test
    func regionsOffAllScreensAreSkipped() {
        let controller = OverlayPanelController(visibleFramesProvider: { self.visibleFrames })
        let offScreen = makeRegion(frame: CGRect(x: 10000, y: 10000, width: 100, height: 20))
        controller.update(translations: [RenderedTranslation(region: offScreen, text: "看不到")], revision: 1)
        #expect(controller.panelCount == 0)
    }

    @Test
    func multipleRegionsOnOneDisplayReuseSingleContainerWindow() {
        let controller = OverlayPanelController(visibleFramesProvider: { self.visibleFrames })
        let items = (0..<8).map { index in
            RenderedTranslation(
                region: makeRegion(frame: CGRect(x: 60, y: 100 + index * 40, width: 200, height: 22), text: "s\(index)"),
                text: "译文 \(index)"
            )
        }
        controller.update(translations: items, revision: 1)
        #expect(controller.panelCount == 8)
        #expect(controller.backingWindowCount == 1)

        controller.hideAll()
        #expect(controller.panelCount == 0)
        #expect(controller.backingWindowCount == 0)
    }

    @Test
    func overlayLayoutSizeCachePreservesRepeatedMeasurements() {
        let first = OverlayLayout.estimatedTextSize(
            for: "Cached measurement sample for overlay",
            maxWidth: GTOverlayMetrics.maxTextWidth,
            maxLines: GTOverlayMetrics.maxLines
        )
        let second = OverlayLayout.estimatedTextSize(
            for: "Cached measurement sample for overlay",
            maxWidth: GTOverlayMetrics.maxTextWidth,
            maxLines: GTOverlayMetrics.maxLines
        )
        #expect(first == second)
        #expect(first.width > 0 && first.height > 0)
    }

    @Test
    func appearanceChangeRecolorsExistingPatchesImmediately() throws {
        let controller = OverlayPanelController(visibleFramesProvider: { self.visibleFrames })
        let region = makeRegion(frame: CGRect(x: 100, y: 300, width: 200, height: 24))
        controller.update(translations: [RenderedTranslation(region: region, text: "外观联动测试")], revision: 1)

        let lightAppearance = try #require(NSAppearance(named: .aqua))
        let darkAppearance = try #require(NSAppearance(named: .darkAqua))

        controller.applyAppearanceForTesting(lightAppearance)
        let lightColors = try #require(controller.patchColorsForTesting(for: region.id))
        let lightBG = try #require(lightColors.background.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.sRGB))

        controller.applyAppearanceForTesting(darkAppearance)
        let darkColors = try #require(controller.patchColorsForTesting(for: region.id))
        let darkBG = try #require(darkColors.background.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.sRGB))

        #expect(lightBG.brightnessComponent > 0.85)
        #expect(darkBG.brightnessComponent < 0.45)
        #expect(lightColors.foreground != darkColors.foreground)
        controller.hideAll()
    }
}
