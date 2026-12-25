import AppKit
import CoreGraphics
import Foundation
import GlobalTranslatorCore
import Testing
@testable import GlobalTranslatorUI

@MainActor
@Suite(.serialized)
struct ScreenshotTranslatedImageTests {
    private func makeSampleImage(width: Int = 120, height: Int = 60) throws -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !condition(), ContinuousClock.now < deadline {
            await Task.yield()
            if condition() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test
    func rendererReplacesPixelsInsideTextBoxAndPreservesUntouchedBackground() throws {
        for isDark in [false, true] {
            let width = 320
            let height = 160
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = try #require(CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            let bg: (CGFloat, CGFloat, CGFloat) = isDark ? (0.08, 0.09, 0.12) : (0.97, 0.97, 0.98)
            ctx.setFillColor(red: bg.0, green: bg.1, blue: bg.2, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // Paint a contrasting stripe representing original glyph pixels inside the box.
            ctx.setFillColor(red: isDark ? 0.95 : 0.1, green: isDark ? 0.95 : 0.1, blue: isDark ? 0.95 : 0.12, alpha: 1.0)
            ctx.fill(CGRect(x: 40, y: 60, width: 120, height: 28))
            let base = try #require(ctx.makeImage())
            let before = try #require(base.dataProvider?.data as Data?)

            let rendered = ScreenshotTranslatedImageRenderer.render(
                blocks: [
                    ScreenshotTranslatedBlock(
                        boundingBox: CGRect(x: 40.0 / 320.0, y: 60.0 / 160.0, width: 120.0 / 320.0, height: 28.0 / 160.0),
                        originalText: "Settings",
                        translatedText: "设置",
                        lineCount: 1
                    )
                ],
                onto: base
            )
            #expect(rendered.width == width)
            #expect(rendered.height == height)
            let after = try #require(rendered.dataProvider?.data as Data?)
            #expect(after != before)

            // Corner pixel (0, 0) far from the replaced box must stay untouched.
            let beforeBytes = [UInt8](before)
            let afterBytes = [UInt8](after)
            for channel in 0..<4 {
                #expect(beforeBytes[channel] == afterBytes[channel])
            }
        }
    }

    @Test
    func panelLayoutClampsLargeSelectionCleanlyInsideVisibleFrame() {
        let visible = CGRect(x: 0, y: 0, width: 1_280, height: 720)
        let hugeSelection = CGRect(x: 0, y: 0, width: 1_280, height: 720)
        let layout = ScreenshotTranslatedPanelLayout.panelFrame(
            forScreenFrame: hugeSelection,
            visibleFrame: visible
        )
        #expect(visible.contains(layout.panelFrame))
        #expect(layout.imageDisplaySize.width <= visible.width)
        #expect(layout.imageDisplaySize.height <= visible.height - ScreenshotTranslatedPanelLayout.toolbarReservedHeight)
    }

    @Test
    func narrowSelectionExpandsPanelWidthToFitMeasuredToolbarAndFeedback() throws {
        let visible = CGRect(x: 0, y: 0, width: 1_280, height: 720)
        let image = try makeSampleImage(width: 80, height: 40)
        let controller = ScreenshotTranslatedImagePanelController(
            visibleFramesProvider: { [visible] }
        )
        defer { controller.dismiss() }

        controller.showTranslated(
            originalImage: image,
            translatedImage: image,
            originalText: "Save",
            translatedText: "保存",
            screenFrame: CGRect(x: 400, y: 300, width: 80, height: 40),
            savedImagePath: "/tmp/gt-shot.png",
            statusHint: nil
        )

        let baseFrame = try #require(controller.panelFrameForTesting)
        let baseFit = try #require(controller.measuredToolbarFittingSizeForTesting)
        #expect(baseFrame.width >= baseFit.width)
        #expect(baseFrame.width > 80)
        #expect(visible.contains(baseFrame))

        // Expanding save icon into failure feedback pill must keep panel wide enough without clipping.
        controller.updateSaveState(isSaving: false, feedback: .failed)
        let feedbackFrame = try #require(controller.panelFrameForTesting)
        let feedbackFit = try #require(controller.measuredToolbarFittingSizeForTesting)
        #expect(feedbackFrame.width >= feedbackFit.width)
        #expect(feedbackFrame.width >= baseFrame.width)
        #expect(visible.contains(feedbackFrame))
    }

    @Test
    func statusHintRendersInTranslatedStateAndExpandsToolbarHeight() throws {
        let visible = CGRect(x: 0, y: 0, width: 1_280, height: 720)
        let image = try makeSampleImage(width: 240, height: 120)
        let controller = ScreenshotTranslatedImagePanelController(
            visibleFramesProvider: { [visible] }
        )
        defer { controller.dismiss() }

        let selection = CGRect(x: 320, y: 260, width: 240, height: 120)
        controller.showTranslated(
            originalImage: image,
            translatedImage: image,
            originalText: "Hello",
            translatedText: "你好",
            screenFrame: selection,
            savedImagePath: nil,
            statusHint: "   \n  "
        )
        #expect(controller.stateForTesting.normalizedStatusHint == nil)
        let frameWithoutHint = try #require(controller.panelFrameForTesting)
        let fitWithoutHint = try #require(controller.measuredToolbarFittingSizeForTesting)

        controller.showTranslated(
            originalImage: image,
            translatedImage: image,
            originalText: "Hello",
            translatedText: "你好",
            screenFrame: selection,
            savedImagePath: nil,
            statusHint: "已跳过 1 处网址，其余内容已替换为译文"
        )
        #expect(controller.stateForTesting.normalizedStatusHint == "已跳过 1 处网址，其余内容已替换为译文")
        let frameWithHint = try #require(controller.panelFrameForTesting)
        let fitWithHint = try #require(controller.measuredToolbarFittingSizeForTesting)
        #expect(fitWithHint.height > fitWithoutHint.height)
        #expect(frameWithHint.height > frameWithoutHint.height)
    }

    @Test
    func modalSaveSuspendsMonitorsAndPreventsOutsideDismissOrKeyboardHijack() throws {
        let visible = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let image = try makeSampleImage(width: 240, height: 140)
        let controller = ScreenshotTranslatedImagePanelController(
            visibleFramesProvider: { [visible] }
        )
        defer { controller.dismiss() }

        var dismissed = 0
        var copied = 0
        var saved = 0
        var savedAs = 0
        controller.onDismiss = { dismissed += 1 }
        controller.onCopyImage = { copied += 1 }
        controller.onSaveImage = { saved += 1 }
        controller.onSaveImageAs = { savedAs += 1 }

        controller.showTranslated(
            originalImage: image,
            translatedImage: image,
            originalText: "Settings",
            translatedText: "设置",
            screenFrame: CGRect(x: 420, y: 300, width: 240, height: 140),
            savedImagePath: nil,
            statusHint: nil
        )
        let panel = try #require(controller.panelForTesting)
        #expect(controller.isVisible)
        #expect(controller.activeMonitorCountForTesting > 0)

        // Entering modal Save As pauses monitors and shields all click/key events.
        controller.setModalSavePresented(true)
        #expect(controller.isModalSavePresented)
        #expect(controller.activeMonitorCountForTesting == 0)
        #expect(controller.containsInteraction(at: CGPoint(x: 10, y: 10)))
        #expect(!panel.handleOutsidePointer(at: CGPoint(x: 10, y: 10), windows: []))
        #expect(!panel.handleGlobalEscape(windows: []))
        #expect(!panel.handleLocalKeyDown(
            keyCode: KeyboardShortcutSpec.KeyCode.escape,
            modifiers: [],
            characters: "",
            isKeyWindowOverride: true,
            windows: []
        ))
        #expect(!panel.handleLocalKeyDown(keyCode: 49, modifiers: [], characters: " ", isKeyWindowOverride: true, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 36, modifiers: [], characters: "\r", isKeyWindowOverride: true, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 0, modifiers: .command, characters: "c", isKeyWindowOverride: true, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 0, modifiers: .command, characters: "s", isKeyWindowOverride: true, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 0, modifiers: [.command, .shift], characters: "s", isKeyWindowOverride: true, windows: []))
        #expect(dismissed == 0 && copied == 0 && saved == 0 && savedAs == 0)
        #expect(controller.isVisible)

        // Closing modal Save As restores monitors cleanly.
        controller.setModalSavePresented(false)
        #expect(!controller.isModalSavePresented)
        #expect(controller.activeMonitorCountForTesting > 0)

        // Any visible same-process modal panel is treated as owned UI and never dismisses the panel.
        let modalWindow = NSPanel(
            contentRect: CGRect(x: 900, y: 400, width: 260, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        modalWindow.level = .modalPanel
        modalWindow.hidesOnDeactivate = false
        modalWindow.isReleasedWhenClosed = false
        modalWindow.orderBack(nil)
        defer { modalWindow.orderOut(nil) }

        let modalCenter = CGPoint(x: modalWindow.frame.midX, y: modalWindow.frame.midY)
        #expect(panel.containsOwnedUI(at: modalCenter, windows: [modalWindow]))
        #expect(!panel.handleOutsidePointer(at: modalCenter, windows: [modalWindow]))
        #expect(!panel.handleLocalKeyDown(keyCode: 36, modifiers: [], characters: "\r", isKeyWindowOverride: true, windows: [modalWindow]))
        #expect(dismissed == 0 && copied == 0)

        // Genuine outside click dismisses once no modal panel is open.
        let outsidePoint = CGPoint(x: panel.frame.minX - 50, y: panel.frame.minY - 50)
        #expect(panel.handleOutsidePointer(at: outsidePoint, windows: []))
        #expect(dismissed == 1)
        #expect(!controller.isVisible)
    }

    @Test
    func keyboardShortcutsBlockLoadingAndNonKeyStatesWhileKeepingEscapeAvailable() throws {
        let visible = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let image = try makeSampleImage(width: 240, height: 140)
        let controller = ScreenshotTranslatedImagePanelController(
            visibleFramesProvider: { [visible] }
        )
        defer { controller.dismiss() }

        var dismissed = 0
        var copied = 0
        var saved = 0
        var savedAs = 0
        controller.onDismiss = { dismissed += 1 }
        controller.onCopyImage = { copied += 1 }
        controller.onSaveImage = { saved += 1 }
        controller.onSaveImageAs = { savedAs += 1 }

        // 1. Loading state: Space / Enter / ⌘C / ⌘S / ⇧⌘S are blocked even when key; Esc still works.
        controller.showLoading(
            originalImage: image,
            screenFrame: CGRect(x: 360, y: 300, width: 240, height: 140),
            statusText: "正在识别并替换图片文字…"
        )
        let panel = try #require(controller.panelForTesting)
        #expect(panel.isLoading)
        #expect(!panel.handleLocalKeyDown(keyCode: 49, modifiers: [], characters: " ", isKeyWindowOverride: true, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 36, modifiers: [], characters: "\r", isKeyWindowOverride: true, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 76, modifiers: [], characters: "\r", isKeyWindowOverride: true, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 0, modifiers: .command, characters: "c", isKeyWindowOverride: true, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 0, modifiers: .command, characters: "s", isKeyWindowOverride: true, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 0, modifiers: [.command, .shift], characters: "s", isKeyWindowOverride: true, windows: []))
        #expect(copied == 0 && saved == 0 && savedAs == 0)

        #expect(panel.handleLocalKeyDown(
            keyCode: KeyboardShortcutSpec.KeyCode.escape,
            modifiers: [],
            characters: "",
            isKeyWindowOverride: false,
            windows: []
        ))
        #expect(dismissed == 1)
        #expect(!controller.isVisible)

        // 2. Translated state: non-key window must not hijack same-process shortcuts.
        controller.showTranslated(
            originalImage: image,
            translatedImage: image,
            originalText: "Hello",
            translatedText: "你好",
            screenFrame: CGRect(x: 360, y: 300, width: 240, height: 140),
            savedImagePath: nil,
            statusHint: nil
        )
        #expect(!panel.isLoading)
        #expect(!panel.handleLocalKeyDown(keyCode: 49, modifiers: [], characters: " ", isKeyWindowOverride: false, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 36, modifiers: [], characters: "\r", isKeyWindowOverride: false, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 0, modifiers: .command, characters: "c", isKeyWindowOverride: false, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 0, modifiers: .command, characters: "s", isKeyWindowOverride: false, windows: []))
        #expect(!panel.handleLocalKeyDown(keyCode: 0, modifiers: [.command, .shift], characters: "s", isKeyWindowOverride: false, windows: []))
        #expect(copied == 0 && saved == 0 && savedAs == 0)

        // 3. Translated state as key window: all shortcuts fire cleanly.
        #expect(panel.handleLocalKeyDown(keyCode: 49, modifiers: [], characters: " ", isKeyWindowOverride: true, windows: []))
        #expect(controller.stateForTesting.showOriginal)
        #expect(panel.handleLocalKeyDown(keyCode: 36, modifiers: [], characters: "\r", isKeyWindowOverride: true, windows: []))
        #expect(panel.handleLocalKeyDown(keyCode: 0, modifiers: .command, characters: "c", isKeyWindowOverride: true, windows: []))
        #expect(panel.handleLocalKeyDown(keyCode: 0, modifiers: .command, characters: "s", isKeyWindowOverride: true, windows: []))
        #expect(panel.handleLocalKeyDown(keyCode: 0, modifiers: [.command, .shift], characters: "s", isKeyWindowOverride: true, windows: []))
        #expect(copied == 2)
        #expect(saved == 1)
        #expect(savedAs == 1)
    }

    @Test
    func saveStateGuardsReentrancyAndResetsTransientFeedback() async throws {
        let visible = CGRect(x: 0, y: 0, width: 1_280, height: 720)
        let image = try makeSampleImage(width: 200, height: 100)
        let controller = ScreenshotTranslatedImagePanelController(
            visibleFramesProvider: { [visible] },
            feedbackDelay: .milliseconds(30)
        )
        defer { controller.dismiss() }

        var saveCount = 0
        var saveAsCount = 0
        controller.onSaveImage = { saveCount += 1 }
        controller.onSaveImageAs = { saveAsCount += 1 }

        controller.showTranslated(
            originalImage: image,
            translatedImage: image,
            originalText: "Save",
            translatedText: "保存",
            screenFrame: CGRect(x: 300, y: 260, width: 200, height: 100),
            savedImagePath: nil,
            statusHint: nil
        )
        let panel = try #require(controller.panelForTesting)

        // While saving, repeated ⌘S and ⇧⌘S must be ignored.
        controller.updateSaveState(isSaving: true, feedback: .idle)
        #expect(controller.stateForTesting.isSavingImage)
        #expect(controller.stateForTesting.saveFeedback == .idle)
        #expect(panel.handleLocalKeyDown(keyCode: 0, modifiers: .command, characters: "s", isKeyWindowOverride: true, windows: []))
        #expect(panel.handleLocalKeyDown(keyCode: 0, modifiers: [.command, .shift], characters: "s", isKeyWindowOverride: true, windows: []))
        #expect(saveCount == 0)
        #expect(saveAsCount == 0)

        // Saved feedback displays clearly and resets to idle.
        controller.updateSaveState(isSaving: false, feedback: .saved)
        #expect(!controller.stateForTesting.isSavingImage)
        #expect(controller.stateForTesting.saveFeedback == .saved)
        #expect(ScreenshotTranslatedSaveFeedback.saved.title == "已保存")
        try await waitUntil { controller.stateForTesting.saveFeedback == .idle }

        // Failed feedback displays clearly and resets to idle.
        controller.updateSaveState(isSaving: false, feedback: .failed)
        #expect(controller.stateForTesting.saveFeedback == .failed)
        #expect(ScreenshotTranslatedSaveFeedback.failed.title == "保存失败")
        try await waitUntil { controller.stateForTesting.saveFeedback == .idle }

        // Once idle again, ⌘S and ⇧⌘S work normally.
        #expect(panel.handleLocalKeyDown(keyCode: 0, modifiers: .command, characters: "s", isKeyWindowOverride: true, windows: []))
        #expect(panel.handleLocalKeyDown(keyCode: 0, modifiers: [.command, .shift], characters: "s", isKeyWindowOverride: true, windows: []))
        #expect(saveCount == 1)
        #expect(saveAsCount == 1)
    }
}
