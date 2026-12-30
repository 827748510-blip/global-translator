import AppKit
import Foundation
import Testing
@testable import GlobalTranslatorUI
import GlobalTranslatorCore

@MainActor
@Suite(.serialized)
struct RegionSelectionOverlayTests {
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !condition(), ContinuousClock.now < deadline {
            await Task.yield()
            if condition() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test
    func regionPanelIsNonactivatingAndSupportsEscapeKeyWithoutBecomingMain() {
        let panel = RegionSelectionPanel(contentRect: CGRect(x: 0, y: 0, width: 200, height: 200))
        var escaped = 0
        panel.onEscape = { escaped += 1 }
        #expect(!panel.ignoresMouseEvents)
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(panel.level == .screenSaver)
        panel.cancelOperation(nil)
        #expect(escaped == 1)
        #expect(NullRegionSelector().isSelecting == false)
    }

    @Test
    func completedTinyDragReturnsUnusableRectNotCancel() async throws {
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }
        overlay.handlePointerForTesting(.down, at: CGPoint(x: 10, y: 10))
        overlay.handlePointerForTesting(.dragged, at: CGPoint(x: 12, y: 11))
        overlay.handlePointerForTesting(.up, at: CGPoint(x: 12, y: 11))
        let outcome = await selection.value
        #expect(outcome == .completed(CGRect(x: 10, y: 10, width: 2, height: 1)))
        #expect(!ScreenshotTranslateSupport.isUsableRegion(CGRect(x: 10, y: 10, width: 2, height: 1)))
        #expect(!overlay.isSelecting)
    }

    @Test
    func explicitCancelReturnsCancelled() async throws {
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }
        overlay.cancel()
        let outcome = await selection.value
        #expect(outcome == .cancelled)
        #expect(!overlay.isSelecting)
    }

    @Test
    func crossScreenDragClampsPreviewToStartingDisplay() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let start = CGPoint(x: primary.frame.maxX - 40, y: primary.frame.midY)
        let outside = CGPoint(x: primary.frame.maxX + 200, y: primary.frame.midY + 60)
        overlay.handlePointerForTesting(.down, at: start)
        overlay.handlePointerForTesting(.dragged, at: outside)
        let preview = overlay.displayedSelectionRectForTesting
        #expect(preview.maxX <= primary.frame.maxX + 0.01)

        overlay.handlePointerForTesting(.up, at: outside)
        #expect(overlay.isEditingSelectionForTesting)
        overlay.confirmSelectionForTesting(action: .translate)
        let outcome = await selection.value
        guard case .completed(let result) = outcome else {
            Issue.record("expected completed result")
            return
        }
        #expect(result.rect.maxX <= primary.frame.maxX + 0.01)
    }

    @Test
    func hoverAndClickSnapsToDetectedWindowAndDragOverridesIt() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let windowFrame = CGRect(
            x: primary.frame.minX + 120,
            y: primary.frame.minY + 120,
            width: 360,
            height: 240
        )
        let candidate = ScreenshotWindowCandidate(windowID: 42, ownerPID: 500, frame: windowFrame)
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [candidate] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let insidePoint = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        overlay.handleHoverForTesting(at: insidePoint)
        #expect(overlay.hoveredWindowRectForTesting == windowFrame)

        overlay.handlePointerForTesting(.down, at: insidePoint)
        overlay.handlePointerForTesting(.up, at: insidePoint)
        #expect(overlay.isEditingSelectionForTesting)
        #expect(overlay.displayedSelectionRectForTesting == windowFrame)
        overlay.confirmSelectionForTesting(action: .copyImage)

        let clickOutcome = await selection.value
        guard case .completed(let clickResult) = clickOutcome else {
            Issue.record("expected window click result")
            return
        }
        #expect(clickResult.rect == windowFrame)
        #expect(clickResult.action == .copyImage)

        let dragTask = Task { @MainActor in
            await overlay.selectRegion()
        }
        try await waitUntil { overlay.isSelecting }
        let customStart = CGPoint(x: primary.frame.minX + 40, y: primary.frame.minY + 40)
        let customEnd = CGPoint(x: primary.frame.minX + 180, y: primary.frame.minY + 160)
        overlay.handlePointerForTesting(.down, at: customStart)
        overlay.handlePointerForTesting(.dragged, at: customEnd)
        overlay.handlePointerForTesting(.up, at: customEnd)
        #expect(overlay.isEditingSelectionForTesting)
        overlay.confirmSelectionForTesting(action: .translate)
        let dragOutcome = await dragTask.value
        guard case .completed(let dragResult) = dragOutcome else {
            Issue.record("expected custom drag result")
            return
        }
        #expect(dragResult.rect == CGRect(x: customStart.x, y: customStart.y, width: 140, height: 120))
    }

    @Test
    func annotationToolsUndoClearAndLocalExportCoordinatesWorkEndToEnd() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 100, y: primary.frame.minY + 100)
        let selEnd = CGPoint(x: primary.frame.minX + 500, y: primary.frame.minY + 400)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)
        #expect(overlay.isEditingSelectionForTesting)

        overlay.selectToolForTesting(.rectangle)
        overlay.selectColorForTesting(.blue)
        overlay.handlePointerForTesting(.down, at: CGPoint(x: selStart.x + 20, y: selStart.y + 30))
        overlay.handlePointerForTesting(.dragged, at: CGPoint(x: selStart.x + 120, y: selStart.y + 90))
        overlay.handlePointerForTesting(.up, at: CGPoint(x: selStart.x + 120, y: selStart.y + 90))
        #expect(overlay.annotationsCountForTesting == 1)

        overlay.selectToolForTesting(.arrow)
        overlay.selectColorForTesting(.green)
        overlay.handlePointerForTesting(.down, at: CGPoint(x: selStart.x + 40, y: selStart.y + 50))
        overlay.handlePointerForTesting(.dragged, at: CGPoint(x: selStart.x + 160, y: selStart.y + 150))
        overlay.handlePointerForTesting(.up, at: CGPoint(x: selStart.x + 160, y: selStart.y + 150))
        #expect(overlay.annotationsCountForTesting == 2)

        overlay.undoAnnotationForTesting()
        #expect(overlay.annotationsCountForTesting == 1)

        overlay.addTextAnnotationForTesting("重点检查这里", at: CGPoint(x: selStart.x + 150, y: selStart.y + 220))
        #expect(overlay.annotationsCountForTesting == 2)

        overlay.clearAnnotationsForTesting()
        #expect(overlay.annotationsCountForTesting == 0)

        overlay.selectToolForTesting(.rectangle)
        overlay.selectColorForTesting(.red)
        overlay.handlePointerForTesting(.down, at: CGPoint(x: selStart.x + 10, y: selStart.y + 20))
        overlay.handlePointerForTesting(.dragged, at: CGPoint(x: selStart.x + 110, y: selStart.y + 120))
        overlay.handlePointerForTesting(.up, at: CGPoint(x: selStart.x + 110, y: selStart.y + 120))
        overlay.addTextAnnotationForTesting("备注 Note", at: CGPoint(x: selStart.x + 140, y: selStart.y + 200))

        overlay.confirmSelectionForTesting(action: .saveImage)
        let outcome = await selection.value
        guard case .completed(let result) = outcome else {
            Issue.record("expected completed annotated result")
            return
        }
        #expect(result.action == .saveImage)
        #expect(result.annotations.count == 2)
        #expect(result.annotations[0].kind == .rectangle(rect: CGRect(x: 10, y: 20, width: 100, height: 100), lineWidth: ScreenshotAnnotationRenderer.defaultLineWidth))
        if case .text(let topLeft, let text, _) = result.annotations[1].kind {
            #expect(text == "备注 Note")
            #expect(abs(topLeft.x - 140) < 1)
            #expect(abs(topLeft.y - 200) < 1)
        } else {
            Issue.record("expected second annotation to be text")
        }
    }

    @Test
    func annotationRendererDrawsOntoImageAndToolbarPlacementStaysInBounds() throws {
        let width = 400
        let height = 300
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let baseImage = try #require(context.makeImage())
        let beforeData = try #require(baseImage.dataProvider?.data as Data?)

        let annotations: [ScreenshotAnnotationItem] = [
            ScreenshotAnnotationItem(kind: .rectangle(rect: CGRect(x: 20, y: 30, width: 140, height: 80), lineWidth: 3), color: .red),
            ScreenshotAnnotationItem(kind: .arrow(start: CGPoint(x: 180, y: 40), end: CGPoint(x: 320, y: 140), lineWidth: 3), color: .yellow),
            ScreenshotAnnotationItem(kind: .text(topLeft: CGPoint(x: 40, y: 260), text: "自动化检查 Note", fontSize: 15), color: .blue)
        ]
        let rendered = ScreenshotAnnotationRenderer.render(
            annotations: annotations,
            onto: baseImage,
            selectionPointSize: CGSize(width: 200, height: 150)
        )
        #expect(rendered.width == width)
        #expect(rendered.height == height)
        let afterData = try #require(rendered.dataProvider?.data as Data?)
        #expect(afterData != beforeData)

        let container = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        let toolbarSize = CGSize(width: 420, height: 38)
        let bottomEdgeOrigin = ScreenshotToolbarPlacement.origin(
            for: CGRect(x: 100, y: 4, width: 300, height: 200),
            toolbarSize: toolbarSize,
            in: container
        )
        #expect(bottomEdgeOrigin.y >= 204)
        #expect(container.contains(CGRect(origin: bottomEdgeOrigin, size: toolbarSize)))

        let fullScreenOrigin = ScreenshotToolbarPlacement.origin(
            for: container,
            toolbarSize: toolbarSize,
            in: container
        )
        #expect(container.contains(CGRect(origin: fullScreenOrigin, size: toolbarSize)))
    }

    @Test
    func sizeBadgePlacementAvoidsToolbarAcrossAllSelectionSizes() {
        let container = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        let badgeSize = CGSize(width: 72, height: 22)
        let toolbarSize = CGSize(width: 340, height: 40)

        let cases: [CGRect] = [
            CGRect(x: 300, y: 300, width: 120, height: 80),   // narrow centered
            CGRect(x: 100, y: 4, width: 220, height: 120),    // bottom edge (toolbar flips above)
            CGRect(x: 100, y: 740, width: 280, height: 56),   // top edge (badge moves inside)
            container                                          // full screen
        ]

        for selection in cases {
            let toolbarOrigin = ScreenshotToolbarPlacement.origin(
                for: selection,
                toolbarSize: toolbarSize,
                in: container
            )
            let toolbarFrame = CGRect(origin: toolbarOrigin, size: toolbarSize)
            let badgeOrigin = ScreenshotBadgePlacement.origin(
                for: selection,
                badgeSize: badgeSize,
                toolbarFrame: toolbarFrame,
                in: container
            )
            let badgeFrame = CGRect(origin: badgeOrigin, size: badgeSize)
            #expect(container.contains(badgeFrame))
            #expect(!badgeFrame.intersects(toolbarFrame))
        }
    }

    @Test
    func toolbarProgressiveColorDisclosureAndUndoRedoWorkCleanly() async throws {
        let state = ScreenshotAnnotationToolbarState()
        #expect(!state.showsColorPalette)
        state.activeTool = .rectangle
        #expect(state.showsColorPalette)
        state.activeTool = .none
        #expect(!state.showsColorPalette)
        state.isEditingText = true
        #expect(state.showsColorPalette)

        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 100, y: primary.frame.minY + 100)
        let selEnd = CGPoint(x: primary.frame.minX + 420, y: primary.frame.minY + 340)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)
        #expect(overlay.isEditingSelectionForTesting)

        overlay.addTextAnnotationForTesting("第一条", at: CGPoint(x: selStart.x + 20, y: selStart.y + 80))
        #expect(overlay.annotationsCountForTesting == 1)
        #expect(overlay.hasToolbarRedoActionForTesting)
        #expect(!overlay.canRedoForTesting)

        overlay.undoAnnotationForTesting()
        #expect(overlay.annotationsCountForTesting == 0)
        #expect(overlay.canRedoForTesting)

        overlay.triggerToolbarRedoForTesting()
        #expect(overlay.annotationsCountForTesting == 1)
        #expect(!overlay.canRedoForTesting)

        // Adding a new annotation clears redo history.
        overlay.undoAnnotationForTesting()
        #expect(overlay.canRedoForTesting)
        overlay.addTextAnnotationForTesting("第二条", at: CGPoint(x: selStart.x + 30, y: selStart.y + 120))
        #expect(!overlay.canRedoForTesting)
        overlay.redoAnnotationForTesting()
        #expect(overlay.annotationsCountForTesting == 1)

        overlay.confirmSelectionForTesting(action: .translate)
        _ = await selection.value
    }

    @Test
    func doubleClickInsideSelectionCopiesScreenshotAcrossIdleAndShapeTools() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }

        // 1. Idle (.none) tool: double-click inside selection copies without jitter shift.
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let idleSelection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 100, y: primary.frame.minY + 100)
        let selEnd = CGPoint(x: primary.frame.minX + 420, y: primary.frame.minY + 340)
        let expectedRect = CGRect(x: selStart.x, y: selStart.y, width: 320, height: 240)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)
        #expect(overlay.isEditingSelectionForTesting)

        let insideCenter = CGPoint(x: expectedRect.midX, y: expectedRect.midY)
        overlay.handlePointerForTesting(.down, at: insideCenter, clickCount: 1)
        overlay.handlePointerForTesting(.up, at: insideCenter, clickCount: 1)
        overlay.handlePointerForTesting(.down, at: insideCenter, clickCount: 2)
        overlay.handlePointerForTesting(.dragged, at: CGPoint(x: insideCenter.x + 2, y: insideCenter.y - 2), clickCount: 1)
        overlay.handlePointerForTesting(.up, at: CGPoint(x: insideCenter.x + 2, y: insideCenter.y - 2), clickCount: 1)

        guard case .completed(let idleResult) = await idleSelection.value else {
            Issue.record("expected idle double-click to complete selection")
            return
        }
        #expect(idleResult.action == .copyImage)
        #expect(idleResult.rect == expectedRect)

        // 2. Active .rectangle tool: double-click does NOT copy; stays in editing mode for fast consecutive shapes.
        let rectSelection = Task { @MainActor in
            await overlay.selectRegion()
        }
        try await waitUntil { overlay.isSelecting }
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)
        overlay.selectToolForTesting(.rectangle)
        overlay.handlePointerForTesting(.down, at: CGPoint(x: selStart.x + 20, y: selStart.y + 20))
        overlay.handlePointerForTesting(.dragged, at: CGPoint(x: selStart.x + 110, y: selStart.y + 90))
        overlay.handlePointerForTesting(.up, at: CGPoint(x: selStart.x + 110, y: selStart.y + 90))
        #expect(overlay.annotationsCountForTesting == 1)

        overlay.handlePointerForTesting(.down, at: insideCenter, clickCount: 2)
        overlay.handlePointerForTesting(.dragged, at: CGPoint(x: insideCenter.x + 60, y: insideCenter.y + 40), clickCount: 1)
        overlay.handlePointerForTesting(.up, at: CGPoint(x: insideCenter.x + 60, y: insideCenter.y + 40), clickCount: 1)
        #expect(overlay.isSelecting)
        #expect(overlay.isEditingSelectionForTesting)
        #expect(overlay.annotationsCountForTesting == 2)
        overlay.confirmSelectionForTesting(action: .copyImage)
        guard case .completed(let rectResult) = await rectSelection.value else {
            Issue.record("expected rectangle selection to complete on explicit confirm")
            return
        }
        #expect(rectResult.action == .copyImage)
        #expect(rectResult.annotations.count == 2)

        // 3. Active .arrow tool: double-click stays in editing mode and does not dismiss.
        let arrowSelection = Task { @MainActor in
            await overlay.selectRegion()
        }
        try await waitUntil { overlay.isSelecting }
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)
        overlay.selectToolForTesting(.arrow)
        overlay.handlePointerForTesting(.down, at: insideCenter, clickCount: 2)
        overlay.handlePointerForTesting(.up, at: insideCenter, clickCount: 1)
        #expect(overlay.isSelecting)
        #expect(overlay.isEditingSelectionForTesting)
        overlay.cancel()
        let arrowOutcome = await arrowSelection.value
        #expect(arrowOutcome == .cancelled)

        // 4. Double-clicking a detected window directly from .picking snaps and copies.
        let windowFrame = CGRect(x: primary.frame.minX + 140, y: primary.frame.minY + 140, width: 300, height: 200)
        let candidate = ScreenshotWindowCandidate(windowID: 88, ownerPID: 501, frame: windowFrame)
        let windowOverlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [candidate] }
        )
        let windowTask = Task { @MainActor in
            await windowOverlay.selectRegion()
        }
        defer { windowOverlay.cancel() }
        try await waitUntil { windowOverlay.isSelecting }

        let windowCenter = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        windowOverlay.handleHoverForTesting(at: windowCenter)
        windowOverlay.handlePointerForTesting(.down, at: windowCenter, clickCount: 1)
        windowOverlay.handlePointerForTesting(.up, at: windowCenter, clickCount: 1)
        #expect(windowOverlay.isEditingSelectionForTesting)
        windowOverlay.handlePointerForTesting(.down, at: windowCenter, clickCount: 2)
        windowOverlay.handlePointerForTesting(.up, at: windowCenter, clickCount: 1)
        guard case .completed(let windowResult) = await windowTask.value else {
            Issue.record("expected window double-click to copy")
            return
        }
        #expect(windowResult.action == .copyImage)
        #expect(windowResult.rect == windowFrame)
    }

    @Test
    func doubleClickOnTextAnnotationOrResizeHandleDoesNotCopy() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let textTask = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 100, y: primary.frame.minY + 100)
        let selEnd = CGPoint(x: primary.frame.minX + 420, y: primary.frame.minY + 340)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)

        let textAnchor = CGPoint(x: selStart.x + 40, y: selStart.y + 180)
        overlay.addTextAnnotationForTesting("备注测试", at: textAnchor)
        let textBadgeCenter = CGPoint(x: textAnchor.x + 12, y: textAnchor.y - 10)
        overlay.handlePointerForTesting(.down, at: textBadgeCenter, clickCount: 2)
        overlay.handlePointerForTesting(.up, at: textBadgeCenter, clickCount: 1)
        #expect(overlay.isSelecting)
        #expect(overlay.isEditingTextForTesting)

        overlay.cancel()
        _ = await textTask.value

        let handleTask = Task { @MainActor in
            await overlay.selectRegion()
        }
        try await waitUntil { overlay.isSelecting }
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)

        let topLeftHandle = CGPoint(x: selStart.x, y: selEnd.y)
        overlay.handlePointerForTesting(.down, at: topLeftHandle, clickCount: 2)
        overlay.handlePointerForTesting(.up, at: topLeftHandle, clickCount: 1)
        #expect(overlay.isSelecting)
        #expect(overlay.isEditingSelectionForTesting)

        overlay.cancel()
        _ = await handleTask.value
    }

    @Test
    func commandEShortcutCompletesSelectionWithExtractTextAction() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 100, y: primary.frame.minY + 100)
        let selEnd = CGPoint(x: primary.frame.minX + 420, y: primary.frame.minY + 340)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)
        #expect(overlay.isEditingSelectionForTesting)

        let handled = overlay.handleKeyDownForTesting(modifiers: .command, characters: "e")
        #expect(handled)

        guard case .completed(let result) = await selection.value else {
            Issue.record("expected ⌘E to complete selection")
            return
        }
        #expect(result.action == .extractText)
    }

    @Test
    func commandIShortcutCompletesSelectionWithAnalyzeIntentAction() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 100, y: primary.frame.minY + 100)
        let selEnd = CGPoint(x: primary.frame.minX + 420, y: primary.frame.minY + 340)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)
        #expect(overlay.isEditingSelectionForTesting)

        let handled = overlay.handleKeyDownForTesting(modifiers: .command, characters: "i")
        #expect(handled)

        guard case .completed(let result) = await selection.value else {
            Issue.record("expected ⌘I to complete selection")
            return
        }
        #expect(result.action == .analyzeIntent)
    }

    @Test
    func shiftCommandSShortcutCompletesSelectionWithSaveImageAsAction() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 100, y: primary.frame.minY + 100)
        let selEnd = CGPoint(x: primary.frame.minX + 420, y: primary.frame.minY + 340)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)
        #expect(overlay.isEditingSelectionForTesting)

        let handled = overlay.handleKeyDownForTesting(modifiers: [.command, .shift], characters: "s")
        #expect(handled)

        guard case .completed(let result) = await selection.value else {
            Issue.record("expected ⇧⌘S to complete selection")
            return
        }
        #expect(result.action == .saveImageAs)
    }

    @Test
    func toolbarWidthStaysInvariantAndColorPaletteOpensSeparatelyWithoutDrift() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 120, y: primary.frame.minY + 120)
        let selEnd = CGPoint(x: primary.frame.minX + 920, y: primary.frame.minY + 620)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)
        #expect(overlay.isEditingSelectionForTesting)

        let frameBefore = try #require(overlay.toolbarFrameForTesting)
        let fitBefore = try #require(overlay.toolbarFittingSizeForTesting)
        #expect(abs(frameBefore.width - fitBefore.width) <= 0.5)
        #expect(!overlay.isColorPaletteVisibleForTesting)

        overlay.selectToolForTesting(.rectangle)
        try await Task.sleep(for: .milliseconds(40))
        let frameAfter = try #require(overlay.toolbarFrameForTesting)
        let fitAfter = try #require(overlay.toolbarFittingSizeForTesting)
        #expect(frameAfter == frameBefore)
        #expect(abs(frameAfter.width - fitAfter.width) <= 0.5)
        #expect(overlay.isColorPaletteVisibleForTesting)
        let paletteFrame = try #require(overlay.colorPaletteFrameForTesting)
        #expect(paletteFrame.width > 80)
        #expect(!paletteFrame.intersects(frameAfter))

        overlay.selectToolForTesting(.none)
        let frameReset = try #require(overlay.toolbarFrameForTesting)
        #expect(frameReset == frameBefore)
        #expect(!overlay.isColorPaletteVisibleForTesting)

        overlay.cancel()
        _ = await selection.value
    }

    @Test
    func pointerCaptureLocksOwnershipAcrossToolbarAndCanvasBoundaries() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 120, y: primary.frame.minY + 120)
        let selEnd = CGPoint(x: primary.frame.minX + 920, y: primary.frame.minY + 620)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)

        let toolbarFrame = try #require(overlay.toolbarFrameForTesting)
        let insideToolbar = CGPoint(x: toolbarFrame.midX, y: toolbarFrame.midY)
        let insideCanvas = CGPoint(x: selStart.x + 200, y: selStart.y + 200)

        // Down on toolbar -> slip onto canvas -> up on canvas must ALWAYS pass through to toolbar.
        overlay.selectToolForTesting(.rectangle)
        #expect(overlay.routeLocalPointerForTesting(.down, at: insideToolbar) == true)
        #expect(overlay.routeLocalPointerForTesting(.dragged, at: insideCanvas) == true)
        #expect(overlay.routeLocalPointerForTesting(.up, at: insideCanvas) == true)
        #expect(overlay.annotationsCountForTesting == 0)

        // Down on canvas -> drag across toolbar -> up over toolbar must stay owned by canvas and commit.
        #expect(overlay.routeLocalPointerForTesting(.down, at: insideCanvas) == false)
        #expect(overlay.routeLocalPointerForTesting(.dragged, at: insideToolbar) == false)
        #expect(overlay.routeLocalPointerForTesting(.up, at: insideToolbar) == false)
        #expect(overlay.annotationsCountForTesting == 1)

        overlay.cancel()
        _ = await selection.value
    }

    @Test
    func movingSelectionTranslatesExistingAnnotationsWithoutOutOfBounds() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 100, y: primary.frame.minY + 100)
        let selEnd = CGPoint(x: primary.frame.minX + 500, y: primary.frame.minY + 400)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)

        overlay.selectToolForTesting(.rectangle)
        overlay.handlePointerForTesting(.down, at: CGPoint(x: selStart.x + 20, y: selStart.y + 20))
        overlay.handlePointerForTesting(.dragged, at: CGPoint(x: selStart.x + 120, y: selStart.y + 100))
        overlay.handlePointerForTesting(.up, at: CGPoint(x: selStart.x + 120, y: selStart.y + 100))
        overlay.addTextAnnotationForTesting("跟随移动", at: CGPoint(x: selStart.x + 40, y: selStart.y + 200))

        overlay.selectToolForTesting(.none)
        let center = CGPoint(x: selStart.x + 200, y: selStart.y + 150)
        overlay.handlePointerForTesting(.down, at: center)
        overlay.handlePointerForTesting(.dragged, at: CGPoint(x: center.x + 180, y: center.y + 90))
        overlay.handlePointerForTesting(.up, at: CGPoint(x: center.x + 180, y: center.y + 90))

        overlay.confirmSelectionForTesting(action: .copyImage)
        guard case .completed(let result) = await selection.value else {
            Issue.record("expected completed result after moving selection")
            return
        }
        #expect(result.annotations.count == 2)
        for item in result.annotations {
            switch item.kind {
            case .rectangle(let r, _):
                #expect(r.minX >= 0 && r.minY >= 0)
                #expect(abs(r.minX - 20) < 0.5)
                #expect(abs(r.minY - 20) < 0.5)
            case .text(let topLeft, _, _):
                #expect(topLeft.x >= 0 && topLeft.y >= 0)
                #expect(abs(topLeft.x - 40) < 0.5)
                #expect(abs(topLeft.y - 200) < 0.5)
            case .arrow:
                Issue.record("unexpected arrow")
            }
        }
    }

    @Test
    func changingColorWhileEditingTextUpdatesEditorInPlace() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        let selStart = CGPoint(x: primary.frame.minX + 100, y: primary.frame.minY + 100)
        let selEnd = CGPoint(x: primary.frame.minX + 500, y: primary.frame.minY + 400)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)

        overlay.beginInlineTextEditorForTesting("保留文本与光标", at: CGPoint(x: selStart.x + 60, y: selStart.y + 180))
        let originalEditorID = try #require(overlay.activeTextEditorIDForTesting)
        overlay.selectColorForTesting(.green)
        #expect(overlay.activeTextEditorIDForTesting == originalEditorID)
        #expect(overlay.activeTextEditorTextForTesting == "保留文本与光标")
        #expect(overlay.activeTextEditorColorForTesting == .green)

        overlay.cancel()
        _ = await selection.value
    }

    @Test
    func hintBarCancelButtonReceivesClicksInBothPickingAndEditingUnlessHidden() async throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let overlay = RegionSelectionOverlayController(
            screensProvider: { [primary] },
            windowCandidatesProvider: { [] }
        )
        let selection = Task { @MainActor in
            await overlay.selectRegion()
        }
        defer { overlay.cancel() }
        try await waitUntil { overlay.isSelecting }

        // 1. Picking phase: hint bar hit passes through to SwiftUI button.
        let pickingHintFrame = try #require(overlay.hintFrameInScreenForTesting)
        let pickingHintCenter = CGPoint(x: pickingHintFrame.midX, y: pickingHintFrame.midY)
        #expect(overlay.routeLocalPointerForTesting(.down, at: pickingHintCenter) == true)
        #expect(overlay.routeLocalPointerForTesting(.up, at: pickingHintCenter) == true)

        // 2. Editing phase with selection in lower screen area: hint bar stays visible and clickable.
        let selStart = CGPoint(x: primary.frame.minX + 120, y: primary.frame.minY + 100)
        let selEnd = CGPoint(x: primary.frame.minX + 520, y: primary.frame.minY + 340)
        overlay.handlePointerForTesting(.down, at: selStart)
        overlay.handlePointerForTesting(.dragged, at: selEnd)
        overlay.handlePointerForTesting(.up, at: selEnd)
        #expect(overlay.isEditingSelectionForTesting)

        let editingHintFrame = try #require(overlay.hintFrameInScreenForTesting)
        let cancelArea = CGPoint(x: editingHintFrame.maxX - 24, y: editingHintFrame.midY)
        let insideCanvas = CGPoint(x: selStart.x + 120, y: selStart.y + 120)

        overlay.selectToolForTesting(.rectangle)
        #expect(overlay.routeLocalPointerForTesting(.down, at: cancelArea) == true)
        #expect(overlay.routeLocalPointerForTesting(.dragged, at: insideCanvas) == true)
        #expect(overlay.routeLocalPointerForTesting(.up, at: insideCanvas) == true)
        #expect(overlay.annotationsCountForTesting == 0)

        overlay.cancel()
        let firstOutcome = await selection.value
        #expect(firstOutcome == .cancelled)

        // 3. Editing phase when selection collides with top hint bar: hint hides and does not block canvas.
        let topSelection = Task { @MainActor in
            await overlay.selectRegion()
        }
        try await waitUntil { overlay.isSelecting }
        let topStart = CGPoint(x: primary.frame.minX + 100, y: primary.frame.maxY - 200)
        let topEnd = CGPoint(x: primary.frame.minX + 700, y: primary.frame.maxY - 8)
        overlay.handlePointerForTesting(.down, at: topStart)
        overlay.handlePointerForTesting(.dragged, at: topEnd)
        overlay.handlePointerForTesting(.up, at: topEnd)
        #expect(overlay.isEditingSelectionForTesting)
        #expect(overlay.hintFrameInScreenForTesting == nil)
        #expect(overlay.routeLocalPointerForTesting(.down, at: CGPoint(x: editingHintFrame.midX, y: editingHintFrame.midY)) == false)
        #expect(overlay.routeLocalPointerForTesting(.up, at: CGPoint(x: editingHintFrame.midX, y: editingHintFrame.midY)) == false)

        overlay.cancel()
        _ = await topSelection.value
    }
}
