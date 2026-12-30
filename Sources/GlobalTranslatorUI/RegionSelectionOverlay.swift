import AppKit
import SwiftUI
import GlobalTranslatorCapture
import GlobalTranslatorCore

@MainActor
public protocol RegionSelectionPresenting: AnyObject {
    var isSelecting: Bool { get }
    func selectRegion() async -> RegionSelectionOutcome
    func selectRegion(
        frozenDisplays: [FrozenDisplaySnapshot],
        windowCandidates: [ScreenshotWindowCandidate]?
    ) async -> RegionSelectionOutcome
    func cancel()
}

public extension RegionSelectionPresenting {
    func selectRegion(
        frozenDisplays _: [FrozenDisplaySnapshot],
        windowCandidates _: [ScreenshotWindowCandidate]?
    ) async -> RegionSelectionOutcome {
        await selectRegion()
    }
}

@MainActor
public final class NullRegionSelector: RegionSelectionPresenting {
    public var isSelecting: Bool { false }
    public init() {}
    public func selectRegion() async -> RegionSelectionOutcome { .cancelled }
    public func cancel() {}
}

/// Full-screen dimmed overlay for window auto-detection, region dragging, and annotation.
/// Uses `.nonactivatingPanel` so the user's frontmost app stays active during picking,
/// while allowing key status so `Esc` (`cancelOperation`) works even without
/// Accessibility permission.
public final class RegionSelectionPanel: NSPanel {
    public var onEscape: (() -> Void)?

    public override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask = [.borderless, .nonactivatingPanel],
        backing bufferingType: NSWindow.BackingStoreType = .buffered,
        defer flag: Bool = false
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: bufferingType,
            defer: flag
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

private final class AnnotationDrawingView: NSView {
    var annotationsInLocal: [ScreenshotAnnotationItem] = [] {
        didSet {
            guard oldValue != annotationsInLocal else { return }
            needsDisplay = true
        }
    }
    var editingTextItemID: UUID? {
        didSet {
            guard oldValue != editingTextItemID else { return }
            needsDisplay = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        layer?.shadowOpacity = 0.35
        layer?.shadowRadius = 2.0
        layer?.shadowOffset = CGSize(width: 0, height: -1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        ScreenshotAnnotationRenderer.draw(
            annotations: annotationsInLocal,
            in: context,
            containerWidth: bounds.width,
            editingTextItemID: editingTextItemID,
            shadowEnabled: false
        )
    }
}

private final class DraftAnnotationView: NSView {
    private let shapeLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        shapeLayer.actions = [
            "path": NSNull(),
            "strokeColor": NSNull(),
            "fillColor": NSNull(),
            "lineWidth": NSNull(),
            "hidden": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "shadowPath": NSNull()
        ]
        shapeLayer.lineJoin = .round
        shapeLayer.shadowColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        shapeLayer.shadowOpacity = 0.35
        shapeLayer.shadowRadius = 2.0
        shapeLayer.shadowOffset = CGSize(width: 0, height: -1)
        shapeLayer.isHidden = true
        layer?.addSublayer(shapeLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeLayer.frame = bounds
        CATransaction.commit()
    }

    func update(draft: ScreenshotAnnotationItem?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let draft else {
            shapeLayer.isHidden = true
            shapeLayer.path = nil
            shapeLayer.shadowPath = nil
            return
        }
        let cgColor = ScreenshotAnnotationRenderer.cgColor(for: draft.color)
        switch draft.kind {
        case .rectangle(let rect, let lineWidth):
            let normalized = rect.standardized
            guard normalized.width >= 1, normalized.height >= 1 else {
                shapeLayer.isHidden = true
                shapeLayer.path = nil
                shapeLayer.shadowPath = nil
                return
            }
            let path = CGPath(roundedRect: normalized, cornerWidth: 3, cornerHeight: 3, transform: nil)
            shapeLayer.frame = bounds
            shapeLayer.path = path
            shapeLayer.fillColor = nil
            shapeLayer.strokeColor = cgColor
            shapeLayer.lineWidth = lineWidth
            shapeLayer.shadowPath = nil
            shapeLayer.isHidden = false

        case .arrow(let start, let end, let lineWidth):
            guard let path = ScreenshotAnnotationRenderer.arrowPath(from: start, to: end, lineWidth: lineWidth) else {
                shapeLayer.isHidden = true
                shapeLayer.path = nil
                shapeLayer.shadowPath = nil
                return
            }
            shapeLayer.frame = bounds
            shapeLayer.path = path
            shapeLayer.fillColor = cgColor
            shapeLayer.strokeColor = nil
            shapeLayer.lineWidth = 0
            shapeLayer.shadowPath = path
            shapeLayer.isHidden = false

        case .text:
            shapeLayer.isHidden = true
            shapeLayer.path = nil
            shapeLayer.shadowPath = nil
        }
    }
}

private final class InlineAnnotationTextView: NSTextView {
    var onCommitAndClose: (() -> Void)?
    var onTextChanged: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == KeyboardShortcutSpec.KeyCode.escape {
            onCommitAndClose?()
            return
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command), event.keyCode == 36 || event.keyCode == 76 {
            onCommitAndClose?()
            return
        }
        super.keyDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        onTextChanged?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "a":
                selectAll(nil)
                return true
            case "c":
                copy(nil)
                return true
            case "v":
                paste(nil)
                return true
            case "x":
                cut(nil)
                return true
            case "z":
                undoManager?.undo()
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
private final class InlineAnnotationEditorBox {
    let containerView: NSView
    let textView: InlineAnnotationTextView
    let editingExistingID: UUID?
    var color: ScreenshotAnnotationColor
    let fontSize: CGFloat
    var topLeftInScreen: CGPoint
    private let selectionRectProvider: () -> CGRect
    private weak var canvas: RegionSelectionCanvas?

    init(
        canvas: RegionSelectionCanvas,
        topLeftInScreen: CGPoint,
        initialText: String,
        editingExistingID: UUID?,
        color: ScreenshotAnnotationColor,
        fontSize: CGFloat,
        selectionRectProvider: @escaping () -> CGRect,
        onCommit: @escaping () -> Void
    ) {
        self.canvas = canvas
        self.topLeftInScreen = topLeftInScreen
        self.editingExistingID = editingExistingID
        self.color = color
        self.fontSize = fontSize
        self.selectionRectProvider = selectionRectProvider

        let container = NSView(frame: .zero)
        container.wantsLayer = true
        container.layer?.cornerRadius = ScreenshotAnnotationRenderer.textBadgeCornerRadius
        container.layer?.backgroundColor = ScreenshotAnnotationRenderer.textBadgeBackgroundColor
        container.layer?.borderWidth = ScreenshotAnnotationRenderer.textBadgeBorderWidth
        container.layer?.borderColor = ScreenshotAnnotationRenderer.cgColor(for: color).copy(alpha: 0.88)
            ?? ScreenshotAnnotationRenderer.cgColor(for: color)

        let editorFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let editorColor = ScreenshotAnnotationRenderer.nsColor(for: color)
        let tv = InlineAnnotationTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 30))
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.font = editorFont
        tv.textColor = editorColor
        tv.insertionPointColor = editorColor
        tv.typingAttributes = [
            .font: editorFont,
            .foregroundColor: editorColor
        ]
        let pad = ScreenshotAnnotationRenderer.textBadgePadding
        tv.textContainerInset = NSSize(width: max(0, pad.width - 2), height: max(0, pad.height - 2))
        tv.textContainer?.lineFragmentPadding = 2
        tv.textContainer?.widthTracksTextView = false
        tv.isHorizontallyResizable = false
        tv.isVerticallyResizable = false
        tv.string = initialText

        container.addSubview(tv)
        canvas.addSubview(container)

        self.containerView = container
        self.textView = tv

        tv.onCommitAndClose = onCommit
        tv.onTextChanged = { [weak self] in
            self?.relayout()
        }
        relayout()
    }

    func relayout() {
        guard let canvas, let window = canvas.window,
              let textContainer = textView.textContainer,
              let layoutManager = textView.layoutManager else { return }

        let selectionRect = selectionRectProvider()
        let localAnchor = window.convertFromScreen(CGRect(origin: topLeftInScreen, size: .zero)).origin
        let selectionLocal = window.convertFromScreen(selectionRect)

        let maxAllowedWidth = max(90, selectionLocal.maxX - localAnchor.x - 4)
        textContainer.containerSize = NSSize(width: maxAllowedWidth - 12, height: 10_000)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)

        let minWidth: CGFloat = 86
        let contentWidth = min(maxAllowedWidth, max(minWidth, ceil(used.width) + 18))
        let contentHeight = max(ceil(fontSize * 1.45) + 10, ceil(used.height) + 10)

        let clampedX = min(max(localAnchor.x, selectionLocal.minX + 2), max(selectionLocal.minX + 2, selectionLocal.maxX - contentWidth - 2))
        let originY = max(selectionLocal.minY + 2, localAnchor.y - contentHeight)

        containerView.frame = CGRect(x: clampedX, y: originY, width: contentWidth, height: contentHeight)
        textView.frame = CGRect(x: 2, y: 2, width: contentWidth - 4, height: contentHeight - 4)
        topLeftInScreen = window.convertToScreen(CGRect(x: clampedX, y: originY + contentHeight, width: 0, height: 0)).origin
    }

    func updateColor(_ newColor: ScreenshotAnnotationColor) {
        guard color != newColor else { return }
        color = newColor
        let cgColor = ScreenshotAnnotationRenderer.cgColor(for: newColor)
        let nsColor = ScreenshotAnnotationRenderer.nsColor(for: newColor)
        containerView.layer?.borderColor = cgColor.copy(alpha: 0.88) ?? cgColor
        textView.textColor = nsColor
        textView.insertionPointColor = nsColor
        var attributes = textView.typingAttributes
        attributes[.foregroundColor] = nsColor
        textView.typingAttributes = attributes
        if let storage = textView.textStorage, storage.length > 0 {
            storage.addAttribute(.foregroundColor, value: nsColor, range: NSRange(location: 0, length: storage.length))
        }
    }

    func removeFromSuperview() {
        containerView.removeFromSuperview()
    }
}

final class RegionSelectionCanvas: NSView {
    private static var badgeFont: NSFont {
        NSFont.monospacedDigitSystemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize,
            weight: .medium
        )
    }

    private let backdropLayer = CALayer()
    private let dimLayer = CAShapeLayer()
    private let outerBorderLayer = CAShapeLayer()
    private let innerBorderLayer = CAShapeLayer()
    private let hoverHighlightLayer = CAShapeLayer()
    private let badgeBackgroundLayer = CALayer()
    private let badgeTextLayer = CATextLayer()
    private var handleLayers: [CALayer] = []
    private let annotationView = AnnotationDrawingView(frame: .zero)
    private let draftAnnotationView = DraftAnnotationView(frame: .zero)

    private var lastRenderedSelectionInLocal: CGRect?
    private var lastRenderedHoverInLocal: CGRect?
    private var lastRenderedEditingMode: Bool = false
    private var lastRenderedToolbarFrame: CGRect?
    private var lastRenderedBounds: CGRect = .zero
    private var lastSyncedAnnotations: [ScreenshotAnnotationItem] = []
    private var lastSyncedSelectionOrigin: CGPoint?
    private var lastSyncedSelectionSize: CGSize = .zero
    private var lastBadgeText: String = ""
    private var lastBadgeTextSize: CGSize = .zero
    private var lastBadgeFontSize: CGFloat = 0

    var frozenBackdropScale: CGFloat = 2
    var frozenBackdropImage: CGImage? {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backdropLayer.contentsScale = max(frozenBackdropScale, 1)
            backdropLayer.contents = frozenBackdropImage
            backdropLayer.frame = bounds
            backdropLayer.isHidden = frozenBackdropImage == nil
            CATransaction.commit()
        }
    }

    var selectionRectInScreen: CGRect = .zero {
        didSet {
            guard oldValue != selectionRectInScreen else { return }
            updateLayers()
            syncAnnotationsView()
        }
    }

    var hoveredWindowRectInScreen: CGRect? {
        didSet {
            guard oldValue != hoveredWindowRectInScreen else { return }
            updateLayers()
        }
    }

    var isEditingMode: Bool = false {
        didSet {
            guard oldValue != isEditingMode else { return }
            updateLayers()
        }
    }

    var toolbarFrameInLocal: CGRect? {
        didSet {
            guard oldValue != toolbarFrameInLocal else { return }
            updateLayers()
        }
    }

    var annotationsInScreen: [ScreenshotAnnotationItem] = [] {
        didSet {
            guard oldValue != annotationsInScreen else { return }
            syncAnnotationsView()
        }
    }

    var draftAnnotationInScreen: ScreenshotAnnotationItem? {
        didSet {
            guard oldValue != draftAnnotationInScreen else { return }
            syncDraftLayer()
        }
    }

    var editingTextItemID: UUID? {
        didSet { annotationView.editingTextItemID = editingTextItemID }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        guard let rootLayer = layer else { return }

        let disabledActions: [String: CAAction] = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "hidden": NSNull()
        ]
        backdropLayer.actions = disabledActions
        backdropLayer.contentsGravity = .resize
        backdropLayer.isHidden = true
        rootLayer.addSublayer(backdropLayer)

        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.4).cgColor
        rootLayer.addSublayer(dimLayer)

        outerBorderLayer.fillColor = nil
        outerBorderLayer.lineWidth = 1
        outerBorderLayer.strokeColor = NSColor.black.withAlphaComponent(0.65).cgColor
        rootLayer.addSublayer(outerBorderLayer)

        innerBorderLayer.fillColor = nil
        innerBorderLayer.lineWidth = 1
        innerBorderLayer.strokeColor = NSColor.white.cgColor
        rootLayer.addSublayer(innerBorderLayer)

        hoverHighlightLayer.fillColor = nil
        hoverHighlightLayer.lineWidth = 2.5
        hoverHighlightLayer.strokeColor = NSColor.controlAccentColor.cgColor
        hoverHighlightLayer.isHidden = true
        rootLayer.addSublayer(hoverHighlightLayer)

        for _ in ScreenshotSelectionResizer.resizableHandles {
            let handle = CALayer()
            handle.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
            handle.cornerRadius = 2
            handle.backgroundColor = NSColor.white.cgColor
            handle.borderWidth = 1.5
            handle.borderColor = NSColor.controlAccentColor.cgColor
            handle.shadowColor = NSColor.black.cgColor
            handle.shadowOpacity = 0.38
            handle.shadowRadius = 2.0
            handle.shadowOffset = CGSize(width: 0, height: -1)
            handle.isHidden = true
            rootLayer.addSublayer(handle)
            handleLayers.append(handle)
        }

        badgeBackgroundLayer.cornerRadius = 4
        badgeBackgroundLayer.backgroundColor = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            ? NSColor.black.cgColor
            : NSColor.black.withAlphaComponent(0.72).cgColor
        badgeBackgroundLayer.isHidden = true

        let initialBadgeFont = Self.badgeFont
        badgeTextLayer.font = initialBadgeFont
        badgeTextLayer.fontSize = initialBadgeFont.pointSize
        badgeTextLayer.foregroundColor = NSColor.white.cgColor
        badgeTextLayer.alignmentMode = .center
        badgeTextLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        badgeBackgroundLayer.addSublayer(badgeTextLayer)
        rootLayer.addSublayer(badgeBackgroundLayer)

        annotationView.isHidden = true
        addSubview(annotationView)
        draftAnnotationView.isHidden = true
        addSubview(draftAnnotationView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        badgeTextLayer.contentsScale = scale
        updateLayers()
        syncAnnotationsView()
        syncDraftLayer()
    }

    override func layout() {
        super.layout()
        updateLayers()
        syncAnnotationsView()
        syncDraftLayer()
    }

    private func localRect(for screenRect: CGRect?) -> CGRect {
        guard let window, let screenRect, screenRect.width > 0, screenRect.height > 0 else {
            return .zero
        }
        return window.convertFromScreen(screenRect)
    }

    private func syncAnnotationsView() {
        let localSelection = localRect(for: selectionRectInScreen)
        guard localSelection.width > 0, localSelection.height > 0 else {
            if !annotationView.isHidden { annotationView.isHidden = true }
            if !annotationView.annotationsInLocal.isEmpty {
                annotationView.annotationsInLocal = []
            }
            lastSyncedAnnotations = []
            lastSyncedSelectionOrigin = nil
            lastSyncedSelectionSize = .zero
            if !draftAnnotationView.isHidden {
                draftAnnotationView.isHidden = true
                draftAnnotationView.update(draft: nil)
            }
            return
        }
        if annotationView.isHidden { annotationView.isHidden = false }
        if annotationView.frame != localSelection {
            annotationView.frame = localSelection
        }
        if lastSyncedAnnotations != annotationsInScreen
            || lastSyncedSelectionOrigin != selectionRectInScreen.origin
            || lastSyncedSelectionSize != selectionRectInScreen.size {
            let offset = CGPoint(x: -selectionRectInScreen.minX, y: -selectionRectInScreen.minY)
            annotationView.annotationsInLocal = annotationsInScreen.map { $0.translated(by: offset) }
            lastSyncedAnnotations = annotationsInScreen
            lastSyncedSelectionOrigin = selectionRectInScreen.origin
            lastSyncedSelectionSize = selectionRectInScreen.size
        }
    }

    private func syncDraftLayer() {
        let localSelection = localRect(for: selectionRectInScreen)
        guard localSelection.width > 0, localSelection.height > 0, let draft = draftAnnotationInScreen else {
            if !draftAnnotationView.isHidden {
                draftAnnotationView.isHidden = true
            }
            draftAnnotationView.update(draft: nil)
            return
        }
        if draftAnnotationView.isHidden { draftAnnotationView.isHidden = false }
        if draftAnnotationView.frame != localSelection {
            draftAnnotationView.frame = localSelection
        }
        let offset = CGPoint(x: -selectionRectInScreen.minX, y: -selectionRectInScreen.minY)
        draftAnnotationView.update(draft: draft.translated(by: offset))
    }

    private func updateLayers() {
        let localSelection = localRect(for: selectionRectInScreen)
        let localHover = localSelection.width > 0 ? .zero : localRect(for: hoveredWindowRectInScreen)
        let activeRect = localSelection.width > 0 ? localSelection : localHover
        let showHoverBorder = localSelection.width <= 0 && localHover.width > 0

        guard lastRenderedSelectionInLocal != localSelection
            || lastRenderedHoverInLocal != localHover
            || lastRenderedEditingMode != isEditingMode
            || lastRenderedToolbarFrame != toolbarFrameInLocal
            || lastRenderedBounds != bounds else {
            return
        }
        lastRenderedSelectionInLocal = localSelection
        lastRenderedHoverInLocal = localHover
        lastRenderedEditingMode = isEditingMode
        lastRenderedToolbarFrame = toolbarFrameInLocal
        lastRenderedBounds = bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        backdropLayer.frame = bounds
        dimLayer.frame = bounds
        let dimPath = CGMutablePath()
        dimPath.addRect(bounds)
        if activeRect.width > 0, activeRect.height > 0 {
            dimPath.addRect(activeRect)
            dimLayer.path = dimPath

            if showHoverBorder {
                outerBorderLayer.isHidden = true
                outerBorderLayer.path = nil
                innerBorderLayer.isHidden = true
                innerBorderLayer.path = nil
                hoverHighlightLayer.frame = bounds
                hoverHighlightLayer.path = CGPath(rect: activeRect, transform: nil)
                hoverHighlightLayer.isHidden = false
            } else {
                hoverHighlightLayer.isHidden = true
                hoverHighlightLayer.path = nil
                outerBorderLayer.frame = bounds
                outerBorderLayer.path = CGPath(rect: activeRect.insetBy(dx: -0.5, dy: -0.5), transform: nil)
                outerBorderLayer.isHidden = false

                innerBorderLayer.frame = bounds
                innerBorderLayer.path = CGPath(rect: activeRect, transform: nil)
                innerBorderLayer.isHidden = false
            }

            updateHandles(for: localSelection)
            updateSizeBadge(for: activeRect)
        } else {
            dimLayer.path = dimPath
            outerBorderLayer.isHidden = true
            outerBorderLayer.path = nil
            innerBorderLayer.isHidden = true
            innerBorderLayer.path = nil
            hoverHighlightLayer.isHidden = true
            hoverHighlightLayer.path = nil
            badgeBackgroundLayer.isHidden = true
            for handle in handleLayers {
                handle.isHidden = true
            }
        }
    }

    private func updateHandles(for localSelection: CGRect) {
        let showHandles = isEditingMode && localSelection.width > 0 && localSelection.height > 0
        guard showHandles else {
            for handle in handleLayers {
                handle.isHidden = true
            }
            return
        }
        let cornersOnly = localSelection.width < 48 || localSelection.height < 48
        let points = ScreenshotSelectionResizer.handlePoints(for: localSelection)
        for (index, (kind, point)) in points.enumerated() where index < handleLayers.count {
            let layer = handleLayers[index]
            let shouldHideEdge = cornersOnly && (kind == .top || kind == .right || kind == .bottom || kind == .left)
            layer.position = point
            layer.isHidden = shouldHideEdge
        }
    }

    private func updateSizeBadge(for local: CGRect) {
        let width = Int(local.width.rounded())
        let height = Int(local.height.rounded())
        guard width > 0, height > 0 else {
            badgeBackgroundLayer.isHidden = true
            return
        }
        let text = "\(width) × \(height)"
        let font = Self.badgeFont
        let textSize: CGSize
        if lastBadgeText == text && lastBadgeFontSize == font.pointSize {
            textSize = lastBadgeTextSize
        } else {
            badgeTextLayer.font = font
            badgeTextLayer.fontSize = font.pointSize
            let measured = (text as NSString).size(withAttributes: [.font: font])
            textSize = CGSize(width: ceil(measured.width), height: ceil(measured.height))
            lastBadgeText = text
            lastBadgeTextSize = textSize
            lastBadgeFontSize = font.pointSize
        }
        badgeBackgroundLayer.backgroundColor = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            ? NSColor.black.cgColor
            : NSColor.black.withAlphaComponent(0.72).cgColor
        let padX: CGFloat = 6
        let padY: CGFloat = 3
        let badgeSize = CGSize(width: textSize.width + padX * 2, height: textSize.height + padY * 2)
        let badgeOrigin = ScreenshotBadgePlacement.origin(
            for: local,
            badgeSize: badgeSize,
            toolbarFrame: isEditingMode ? toolbarFrameInLocal : nil,
            in: bounds
        )
        badgeBackgroundLayer.frame = CGRect(origin: badgeOrigin, size: badgeSize)
        badgeTextLayer.frame = CGRect(x: padX, y: padY, width: textSize.width, height: textSize.height)
        badgeTextLayer.string = text
        badgeBackgroundLayer.isHidden = false
    }
}

@MainActor
public final class RegionSelectionOverlayController: RegionSelectionPresenting {
    private enum OverlayPhase: Equatable {
        case idle
        case picking
        case editing(screenIndex: Int)
    }

    private enum DragInteraction {
        case none
        case pickingRegion(downPoint: CGPoint)
        case pendingDoubleClickCopy
        case resizing(handle: SelectionResizeHandle, initialRect: CGRect, startPoint: CGPoint)
        case drawingRect(origin: CGPoint)
        case drawingArrow(start: CGPoint)
        case movingText(itemID: UUID, initialTopLeft: CGPoint, startPoint: CGPoint)
    }

    private enum PointerOwner: Equatable {
        case none
        case hint
        case toolbar
        case colorPalette
        case textEditor
        case canvas
    }

    private enum EditingCursorKind: Equatable {
        case arrow
        case iBeam
        case openHand
        case closedHand
        case crosshair
        case resizeLR
        case resizeUD
        case resizeNWSE
        case resizeNESW
    }

    private static let windowClickTolerance: CGFloat = 6

    private var panels: [RegionSelectionPanel] = []
    private var canvases: [RegionSelectionCanvas] = []
    private var hintViews: [NSView] = []
    private var cachedScreenFrames: [CGRect] = []
    nonisolated(unsafe) private var eventMonitors: [Any] = []

    private var phase: OverlayPhase = .idle
    private var drag = ScreenshotRegionDrag()
    private var dragInteraction: DragInteraction = .none
    private var pointerOwner: PointerOwner = .none
    private var lastAppliedCursorKind: EditingCursorKind?
    private var pendingLiveDragLocation: CGPoint?
    private var liveDragFlushScheduled = false
    private var activeScreenFrame: CGRect?
    private var windowCandidates: [ScreenshotWindowCandidate] = []
    private var hoveredWindowRect: CGRect?
    private var selectionRect: CGRect = .zero
    private var annotations: [ScreenshotAnnotationItem] = []
    private var redoStack: [ScreenshotAnnotationItem] = []
    private var draftAnnotation: ScreenshotAnnotationItem?

    private let hintState = RegionSelectionHintState()
    private let toolbarState = ScreenshotAnnotationToolbarState()
    private var toolbarHostingView: NSHostingView<ScreenshotAnnotationToolbarView>?
    private var colorPaletteHostingView: NSHostingView<ScreenshotAnnotationColorPaletteView>?
    private var cachedToolbarSize: CGSize = .zero
    private var cachedColorPaletteSize: CGSize = .zero
    private var activeTextEditor: InlineAnnotationEditorBox?
    private var didActivateForTextEditing = false
    private var previousFrontmostApplication: NSRunningApplication?

    private var continuation: CheckedContinuation<RegionSelectionOutcome, Never>?
    private var didPushCursor = false
    private let screensProvider: () -> [NSScreen]
    private let windowCandidatesProvider: @MainActor () -> [ScreenshotWindowCandidate]

    public init(
        screensProvider: @escaping () -> [NSScreen] = { NSScreen.screens },
        windowCandidatesProvider: (@MainActor () -> [ScreenshotWindowCandidate])? = nil
    ) {
        self.screensProvider = screensProvider
        self.windowCandidatesProvider = windowCandidatesProvider ?? {
            ScreenshotWindowDetector.onScreenWindows(primaryDisplayFrame: screensProvider().first?.frame)
        }
    }

    deinit {
        for monitor in eventMonitors { NSEvent.removeMonitor(monitor) }
    }

    public func selectRegion() async -> RegionSelectionOutcome {
        await selectRegion(frozenDisplays: [], windowCandidates: nil)
    }

    public func selectRegion(
        frozenDisplays: [FrozenDisplaySnapshot],
        windowCandidates preCapturedWindowCandidates: [ScreenshotWindowCandidate]?
    ) async -> RegionSelectionOutcome {
        cancel()
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            showOverlay(
                frozenDisplays: frozenDisplays,
                preCapturedWindowCandidates: preCapturedWindowCandidates
            )
        }
    }

    public func cancel() {
        finish(.cancelled)
    }

    public var isSelecting: Bool { continuation != nil }

    // MARK: - Test Seams

    public func handlePointerForTesting(_ phase: SelectionPointerPhase, at location: CGPoint, clickCount: Int = 1) {
        handlePointer(phase, at: location, clickCount: clickCount)
    }

    public func handleHoverForTesting(at location: CGPoint) {
        handleMouseMoved(at: location)
    }

    public var displayedSelectionRectForTesting: CGRect {
        if selectionRect.width > 0, selectionRect.height > 0 {
            return selectionRect
        }
        return canvases.first?.selectionRectInScreen ?? clampedPreviewRect()
    }

    public var hoveredWindowRectForTesting: CGRect? {
        hoveredWindowRect
    }

    public var isEditingSelectionForTesting: Bool {
        if case .editing = self.phase { return true }
        return false
    }

    public var isEditingTextForTesting: Bool {
        toolbarState.isEditingText
    }

    public var annotationsCountForTesting: Int {
        annotations.count
    }

    public var toolbarFrameForTesting: CGRect? {
        toolbarHostingView?.frame
    }

    public var toolbarFittingSizeForTesting: CGSize? {
        toolbarHostingView?.fittingSize
    }

    public var colorPaletteFrameForTesting: CGRect? {
        colorPaletteHostingView?.frame
    }

    public var isColorPaletteVisibleForTesting: Bool {
        guard let palette = colorPaletteHostingView else { return false }
        return !palette.isHidden
    }

    public var hintFrameInScreenForTesting: CGRect? {
        for (index, hint) in hintViews.enumerated() where !hint.isHidden {
            if index < canvases.count {
                canvases[index].layoutSubtreeIfNeeded()
            }
            guard let window = hint.window else { continue }
            return window.convertToScreen(hint.convert(hint.bounds, to: nil))
        }
        return nil
    }

    public var activeTextEditorIDForTesting: ObjectIdentifier? {
        activeTextEditor.map { ObjectIdentifier($0.textView) }
    }

    public var activeTextEditorTextForTesting: String? {
        activeTextEditor?.textView.string
    }

    public var activeTextEditorColorForTesting: ScreenshotAnnotationColor? {
        activeTextEditor?.color
    }

    public func beginInlineTextEditorForTesting(_ initialText: String, at screenPoint: CGPoint) {
        guard case .editing = phase else { return }
        openInlineTextEditor(at: screenPoint, initialText: initialText)
    }

    /// Test seam simulating the local NSEvent monitor pointer-capture routing.
    /// Returns true if the event passes through to AppKit/SwiftUI controls.
    public func routeLocalPointerForTesting(
        _ pointerPhase: SelectionPointerPhase,
        at location: CGPoint,
        clickCount: Int = 1
    ) -> Bool {
        let shouldPassThrough = routeLocalMouseEvent(pointerPhase, atScreenLocation: location)
        if !shouldPassThrough {
            handlePointer(pointerPhase, at: location, clickCount: clickCount)
        }
        return shouldPassThrough
    }

    public func annotationItemsForTesting() -> [ScreenshotAnnotationItem] {
        annotations
    }

    public func selectToolForTesting(_ tool: ScreenshotAnnotationTool) {
        selectTool(tool)
    }

    public func selectColorForTesting(_ color: ScreenshotAnnotationColor) {
        selectColor(color)
    }

    public func addTextAnnotationForTesting(_ text: String, at screenPoint: CGPoint) {
        guard case .editing = phase else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let clampedX = min(max(screenPoint.x, selectionRect.minX + 2), max(selectionRect.minX + 2, selectionRect.maxX - 40))
        let clampedY = min(max(screenPoint.y, selectionRect.minY + 24), selectionRect.maxY - 2)
        redoStack.removeAll()
        annotations.append(
            ScreenshotAnnotationItem(
                kind: .text(
                    topLeft: CGPoint(x: clampedX, y: clampedY),
                    text: trimmed,
                    fontSize: ScreenshotAnnotationRenderer.defaultTextFontSize
                ),
                color: toolbarState.activeColor
            )
        )
        syncToolbarAndCanvases()
    }

    public func undoAnnotationForTesting() {
        undoLastAnnotation()
    }

    public func redoAnnotationForTesting() {
        redoLastAnnotation()
    }

    var canRedoForTesting: Bool { toolbarState.canRedo }
    var hasToolbarRedoActionForTesting: Bool { toolbarHostingView?.rootView.onRedo != nil }
    func triggerToolbarRedoForTesting() { toolbarHostingView?.rootView.onRedo?() }

    public func clearAnnotationsForTesting() {
        clearAnnotations()
    }

    public func confirmSelectionForTesting(action: ScreenshotSelectionAction = .translate) {
        confirmSelection(action: action)
    }

    @discardableResult
    public func handleKeyDownForTesting(
        keyCode: UInt16 = 0,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String
    ) -> Bool {
        handleLocalKeyDown(keyCode: keyCode, modifiers: modifiers, characters: characters)
    }

    // MARK: - Overlay Lifecycle

    private func showOverlay(
        frozenDisplays: [FrozenDisplaySnapshot],
        preCapturedWindowCandidates: [ScreenshotWindowCandidate]?
    ) {
        resetEditingState()
        phase = .picking
        let screens = screensProvider()
        let screenFrames = screens.map(\.frame)
        windowCandidates = preCapturedWindowCandidates ?? windowCandidatesProvider()
        let mouseLocation = NSEvent.mouseLocation

        if screenFrames == cachedScreenFrames, panels.count == screens.count, !panels.isEmpty {
            var keyPanel: RegionSelectionPanel?
            for (index, panel) in panels.enumerated() {
                let matchedSnapshot = matchingFrozenSnapshot(for: screens[index], in: frozenDisplays)
                canvases[index].frozenBackdropScale = matchedSnapshot?.scale ?? max(screens[index].backingScaleFactor, 1)
                canvases[index].frozenBackdropImage = matchedSnapshot?.image
                canvases[index].selectionRectInScreen = .zero
                canvases[index].hoveredWindowRectInScreen = nil
                canvases[index].isEditingMode = false
                canvases[index].annotationsInScreen = []
                canvases[index].draftAnnotationInScreen = nil
                canvases[index].editingTextItemID = nil
                hintViews[index].isHidden = false
                if screenFrames[index].contains(mouseLocation), keyPanel == nil {
                    keyPanel = panel
                    panel.makeKeyAndOrderFront(nil)
                } else {
                    panel.orderFrontRegardless()
                }
            }
            if keyPanel == nil, let first = panels.first {
                first.makeKeyAndOrderFront(nil)
            }
        } else {
            for panel in panels { panel.orderOut(nil) }
            var newPanels: [RegionSelectionPanel] = []
            var newCanvases: [RegionSelectionCanvas] = []
            var newHintViews: [NSView] = []
            var keyPanel: RegionSelectionPanel?
            for screen in screens {
                let panel = RegionSelectionPanel(contentRect: screen.frame)
                panel.onEscape = { [weak self] in
                    self?.handleEscapeKey()
                }
                let canvas = RegionSelectionCanvas(frame: CGRect(origin: .zero, size: screen.frame.size))
                canvas.autoresizingMask = [.width, .height]
                let matchedSnapshot = matchingFrozenSnapshot(for: screen, in: frozenDisplays)
                canvas.frozenBackdropScale = matchedSnapshot?.scale ?? max(screen.backingScaleFactor, 1)
                canvas.frozenBackdropImage = matchedSnapshot?.image
                let hosting = NSHostingView(rootView: RegionSelectionHintView(
                    state: hintState,
                    onCancel: { [weak self] in
                        self?.finish(.cancelled)
                    }
                ))
                hosting.translatesAutoresizingMaskIntoConstraints = false
                canvas.addSubview(hosting)
                let notchInset = max(CGFloat(0), screen.frame.maxY - screen.visibleFrame.maxY)
                let topOffset = max(CGFloat(16), notchInset + 16)
                NSLayoutConstraint.activate([
                    hosting.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
                    hosting.topAnchor.constraint(equalTo: canvas.topAnchor, constant: topOffset)
                ])
                panel.contentView = canvas
                if screen.frame.contains(mouseLocation), keyPanel == nil {
                    keyPanel = panel
                    panel.makeKeyAndOrderFront(nil)
                } else {
                    panel.orderFrontRegardless()
                }
                newPanels.append(panel)
                newCanvases.append(canvas)
                newHintViews.append(hosting)
            }
            if keyPanel == nil, let first = newPanels.first {
                first.makeKeyAndOrderFront(nil)
            }
            self.panels = newPanels
            self.canvases = newCanvases
            self.hintViews = newHintViews
            self.cachedScreenFrames = screenFrames
        }

        NSCursor.crosshair.push()
        didPushCursor = true
        updateHoveredWindow(at: mouseLocation)
        startMonitors()
    }

    private func startMonitors() {
        stopMonitors()
        var monitors: [Any] = []
        let mouseMask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]

        if let globalMouse = NSEvent.addGlobalMonitorForEvents(matching: mouseMask, handler: { [weak self] event in
            let phase = Self.phase(event.type)
            let location = NSEvent.mouseLocation
            let clickCount = event.type == .leftMouseDown ? event.clickCount : 1
            guard let self else { return }
            assert(Thread.isMainThread)
            MainActor.assumeIsolated {
                self.dispatchLivePointer(phase, at: location, clickCount: clickCount)
            }
        }) {
            monitors.append(globalMouse)
        }

        if let localMouse = NSEvent.addLocalMonitorForEvents(matching: mouseMask, handler: { [weak self] event in
            let phase = Self.phase(event.type)
            let location = NSEvent.mouseLocation
            let clickCount = event.type == .leftMouseDown ? event.clickCount : 1
            guard let self else { return event }
            assert(Thread.isMainThread)
            let shouldPassThrough = MainActor.assumeIsolated { () -> Bool in
                self.routeLocalMouseEvent(phase, atScreenLocation: location)
            }
            if shouldPassThrough {
                return event
            }
            MainActor.assumeIsolated {
                self.dispatchLivePointer(phase, at: location, clickCount: clickCount)
            }
            return nil
        }) {
            monitors.append(localMouse)
        }

        if let globalMove = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] _ in
            let location = NSEvent.mouseLocation
            guard let self else { return }
            assert(Thread.isMainThread)
            MainActor.assumeIsolated {
                self.handleMouseMoved(at: location)
            }
        }) {
            monitors.append(globalMove)
        }

        if let localMove = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            let location = NSEvent.mouseLocation
            guard let self else { return event }
            assert(Thread.isMainThread)
            MainActor.assumeIsolated {
                self.handleMouseMoved(at: location)
            }
            return event
        }) {
            monitors.append(localMove)
        }

        if let rightGlobal = NSEvent.addGlobalMonitorForEvents(matching: .rightMouseDown, handler: { [weak self] _ in
            guard let self else { return }
            assert(Thread.isMainThread)
            MainActor.assumeIsolated { self.handleEscapeKey() }
        }) {
            monitors.append(rightGlobal)
        }

        if let rightLocal = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown, handler: { [weak self] event in
            let location = NSEvent.mouseLocation
            guard let self else { return event }
            assert(Thread.isMainThread)
            let shouldPassThrough = MainActor.assumeIsolated { () -> Bool in
                if let editor = self.activeTextEditor, let window = editor.containerView.window {
                    let local = window.convertFromScreen(CGRect(origin: location, size: .zero)).origin
                    let pointInEditor = editor.containerView.convert(local, from: nil)
                    if editor.containerView.bounds.contains(pointInEditor) {
                        return true
                    }
                }
                return false
            }
            if shouldPassThrough {
                return event
            }
            MainActor.assumeIsolated { self.handleEscapeKey() }
            return nil
        }) {
            monitors.append(rightLocal)
        }

        if let globalKey = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == KeyboardShortcutSpec.KeyCode.escape else { return }
            guard let self else { return }
            assert(Thread.isMainThread)
            MainActor.assumeIsolated {
                self.handleEscapeKey()
            }
        }) {
            monitors.append(globalKey)
        }

        if let localKey = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self else { return event }
            assert(Thread.isMainThread)
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let consumed = MainActor.assumeIsolated { () -> Bool in
                self.handleLocalKeyDown(keyCode: keyCode, modifiers: modifiers, characters: chars)
            }
            return consumed ? nil : event
        }) {
            monitors.append(localKey)
        }

        eventMonitors = monitors
    }

    private func routeLocalMouseEvent(_ pointerPhase: SelectionPointerPhase, atScreenLocation location: CGPoint) -> Bool {
        switch pointerPhase {
        case .down:
            let owner = hitTestPointerOwner(atScreenLocation: location)
            pointerOwner = owner
            return owner != .canvas
        case .dragged:
            if pointerOwner == .none {
                let owner = hitTestPointerOwner(atScreenLocation: location)
                return owner != .canvas
            }
            return pointerOwner != .canvas
        case .up:
            let owner = pointerOwner == .none
                ? hitTestPointerOwner(atScreenLocation: location)
                : pointerOwner
            pointerOwner = .none
            return owner != .canvas
        }
    }

    private func hitTestPointerOwner(atScreenLocation location: CGPoint) -> PointerOwner {
        for hint in hintViews where !hint.isHidden {
            guard let window = hint.window else { continue }
            let local = window.convertFromScreen(CGRect(origin: location, size: .zero)).origin
            if hint.bounds.contains(hint.convert(local, from: nil)) {
                return .hint
            }
        }
        if case .picking = phase {
            return .canvas
        }
        if let palette = colorPaletteHostingView, !palette.isHidden, let window = palette.window {
            let local = window.convertFromScreen(CGRect(origin: location, size: .zero)).origin
            if palette.bounds.contains(palette.convert(local, from: nil)) {
                return .colorPalette
            }
        }
        if let toolbar = toolbarHostingView, !toolbar.isHidden, let window = toolbar.window {
            let local = window.convertFromScreen(CGRect(origin: location, size: .zero)).origin
            if toolbar.bounds.contains(toolbar.convert(local, from: nil)) {
                return .toolbar
            }
        }
        if let editor = activeTextEditor, let window = editor.containerView.window {
            let local = window.convertFromScreen(CGRect(origin: location, size: .zero)).origin
            if editor.containerView.bounds.contains(editor.containerView.convert(local, from: nil)) {
                return .textEditor
            }
        }
        return .canvas
    }

    private func dispatchLivePointer(_ pointerPhase: SelectionPointerPhase, at location: CGPoint, clickCount: Int) {
        switch pointerPhase {
        case .down:
            pendingLiveDragLocation = nil
            liveDragFlushScheduled = false
            handlePointer(.down, at: location, clickCount: clickCount)
        case .dragged:
            pendingLiveDragLocation = location
            guard !liveDragFlushScheduled else { return }
            liveDragFlushScheduled = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.flushPendingLiveDrag()
                }
            }
        case .up:
            flushPendingLiveDrag()
            handlePointer(.up, at: location, clickCount: clickCount)
        }
    }

    private func flushPendingLiveDrag() {
        liveDragFlushScheduled = false
        guard let location = pendingLiveDragLocation else { return }
        pendingLiveDragLocation = nil
        handlePointer(.dragged, at: location, clickCount: 1)
    }

    private func handleMouseMoved(at location: CGPoint) {
        guard continuation != nil else { return }
        switch phase {
        case .picking:
            guard !drag.isDragging else { return }
            updateHoveredWindow(at: location)
        case .editing:
            updateCursorForEditing(at: location)
        case .idle:
            break
        }
    }

    private func handlePointer(_ pointerPhase: SelectionPointerPhase, at location: CGPoint, clickCount: Int) {
        guard continuation != nil else { return }
        switch phase {
        case .idle:
            break
        case .picking:
            handlePickingPointer(pointerPhase, at: location)
        case .editing:
            handleEditingPointer(pointerPhase, at: location, clickCount: clickCount)
        }
    }

    private func handlePickingPointer(_ pointerPhase: SelectionPointerPhase, at location: CGPoint) {
        switch pointerPhase {
        case .down:
            let frames = resolvedScreenFrames()
            activeScreenFrame = RegionCaptureGeometry.owningScreenFrame(for: location, in: frames)
            drag.begin(at: location)
            dragInteraction = .pickingRegion(downPoint: location)
            updatePickingCanvases()

        case .dragged:
            drag.move(to: location)
            if case .pickingRegion(let downPoint) = dragInteraction {
                let distance = hypot(location.x - downPoint.x, location.y - downPoint.y)
                if distance >= Self.windowClickTolerance {
                    hoveredWindowRect = nil
                }
            }
            updatePickingCanvases()

        case .up:
            let downPoint: CGPoint
            if case .pickingRegion(let origin) = dragInteraction {
                downPoint = origin
            } else {
                downPoint = location
            }
            dragInteraction = .none

            let distance = hypot(location.x - downPoint.x, location.y - downPoint.y)
            guard let outcome = drag.completePointerUp(clampedTo: activeScreenFrame) else { return }
            guard case .completed(let result) = outcome else {
                finish(outcome)
                return
            }

            if distance < Self.windowClickTolerance,
               let windowRect = resolveWindowCandidate(at: location, screenFrame: activeScreenFrame) {
                enterEditing(with: windowRect)
                return
            }

            if ScreenshotTranslateSupport.isUsableRegion(result.rect) {
                enterEditing(with: result.rect)
                return
            }

            finish(outcome)
        }
    }

    private func handleEditingPointer(_ pointerPhase: SelectionPointerPhase, at location: CGPoint, clickCount: Int) {
        switch pointerPhase {
        case .down:
            if activeTextEditor != nil {
                commitActiveTextEditor()
                if toolbarState.activeTool == .text, selectionRect.contains(location) {
                    if let hitID = hitTestTextAnnotation(at: location), clickCount >= 2 {
                        openInlineTextEditor(forExistingID: hitID)
                    } else if hitTestTextAnnotation(at: location) == nil {
                        openInlineTextEditor(at: location)
                    }
                }
                return
            }

            if let handle = activeResizeHandle(at: location, allowMove: false) {
                dragInteraction = .resizing(handle: handle, initialRect: selectionRect, startPoint: location)
                return
            }

            if selectionRect.contains(location) {
                switch toolbarState.activeTool {
                case .none:
                    if let hitItem = hitTestTextAnnotationItem(at: location) {
                        if clickCount >= 2 {
                            openInlineTextEditor(forExistingID: hitItem.id)
                        } else if case .text(let topLeft, _, _) = hitItem.kind {
                            dragInteraction = .movingText(
                                itemID: hitItem.id,
                                initialTopLeft: topLeft,
                                startPoint: location
                            )
                        }
                    } else if clickCount >= 2 {
                        dragInteraction = .pendingDoubleClickCopy
                    } else {
                        dragInteraction = .resizing(
                            handle: .move,
                            initialRect: selectionRect,
                            startPoint: location
                        )
                    }
                case .rectangle:
                    let clamped = clampPoint(location, to: selectionRect)
                    dragInteraction = .drawingRect(origin: clamped)
                case .arrow:
                    let clamped = clampPoint(location, to: selectionRect)
                    dragInteraction = .drawingArrow(start: clamped)
                case .text:
                    if let hitItem = hitTestTextAnnotationItem(at: location) {
                        if clickCount >= 2 {
                            openInlineTextEditor(forExistingID: hitItem.id)
                        } else if case .text(let topLeft, _, _) = hitItem.kind {
                            dragInteraction = .movingText(
                                itemID: hitItem.id,
                                initialTopLeft: topLeft,
                                startPoint: location
                            )
                        }
                    } else {
                        openInlineTextEditor(at: location)
                    }
                }
            }

        case .dragged:
            switch dragInteraction {
            case .none, .pickingRegion, .pendingDoubleClickCopy:
                break
            case .resizing(let handle, let initialRect, let startPoint):
                let bounds = activeScreenFrame ?? selectionRect
                let previousRect = selectionRect
                let delta = CGSize(width: location.x - startPoint.x, height: location.y - startPoint.y)
                let newRect = ScreenshotSelectionResizer.resized(
                    from: initialRect,
                    handle: handle,
                    delta: delta,
                    bounds: bounds,
                    minSize: max(ScreenshotTranslateSupport.minRegionSize, 16)
                )
                selectionRect = newRect
                if handle == .move {
                    let appliedDelta = CGPoint(
                        x: newRect.minX - previousRect.minX,
                        y: newRect.minY - previousRect.minY
                    )
                    if appliedDelta.x != 0 || appliedDelta.y != 0 {
                        annotations = annotations.map { $0.translated(by: appliedDelta) }
                        if let editor = activeTextEditor {
                            editor.topLeftInScreen = CGPoint(
                                x: editor.topLeftInScreen.x + appliedDelta.x,
                                y: editor.topLeftInScreen.y + appliedDelta.y
                            )
                        }
                    }
                    applyEditingCursor(.closedHand)
                }
                syncToolbarAndCanvases()
                repositionToolbar()
                syncHintViewsForEditing()
                activeTextEditor?.relayout()

            case .drawingRect(let origin):
                let current = clampPoint(location, to: selectionRect)
                let rect = CGRect(
                    x: min(origin.x, current.x),
                    y: min(origin.y, current.y),
                    width: abs(current.x - origin.x),
                    height: abs(current.y - origin.y)
                )
                draftAnnotation = ScreenshotAnnotationItem(
                    kind: .rectangle(rect: rect, lineWidth: ScreenshotAnnotationRenderer.defaultLineWidth),
                    color: toolbarState.activeColor
                )
                syncDraftAnnotationOnly()

            case .drawingArrow(let start):
                let current = clampPoint(location, to: selectionRect)
                draftAnnotation = ScreenshotAnnotationItem(
                    kind: .arrow(
                        start: start,
                        end: current,
                        lineWidth: ScreenshotAnnotationRenderer.defaultLineWidth
                    ),
                    color: toolbarState.activeColor
                )
                syncDraftAnnotationOnly()

            case .movingText(let itemID, let initialTopLeft, let startPoint):
                let dx = location.x - startPoint.x
                let dy = location.y - startPoint.y
                let candidateTopLeft = CGPoint(
                    x: min(max(initialTopLeft.x + dx, selectionRect.minX + 2), max(selectionRect.minX + 2, selectionRect.maxX - 36)),
                    y: min(max(initialTopLeft.y + dy, selectionRect.minY + 20), selectionRect.maxY - 2)
                )
                if let index = annotations.firstIndex(where: { $0.id == itemID }),
                   case .text(_, let text, let fontSize) = annotations[index].kind {
                    annotations[index] = ScreenshotAnnotationItem(
                        id: itemID,
                        kind: .text(topLeft: candidateTopLeft, text: text, fontSize: fontSize),
                        color: annotations[index].color
                    )
                    applyEditingCursor(.closedHand)
                    syncToolbarAndCanvases()
                }
            }

        case .up:
            switch dragInteraction {
            case .pendingDoubleClickCopy:
                dragInteraction = .none
                if selectionRect.contains(location) {
                    confirmSelection(action: .copyImage)
                    return
                }
            case .drawingRect:
                if let draft = draftAnnotation,
                   case .rectangle(let rect, _) = draft.kind,
                   rect.width >= 4 || rect.height >= 4 {
                    redoStack.removeAll()
                    annotations.append(draft)
                }
                draftAnnotation = nil
                syncToolbarAndCanvases()
            case .drawingArrow:
                if let draft = draftAnnotation,
                   case .arrow(let start, let end, _) = draft.kind,
                   hypot(end.x - start.x, end.y - start.y) >= 6 {
                    redoStack.removeAll()
                    annotations.append(draft)
                }
                draftAnnotation = nil
                syncToolbarAndCanvases()
            case .none, .pickingRegion, .resizing, .movingText:
                break
            }
            dragInteraction = .none
            updateCursorForEditing(at: location)
        }
    }

    private func enterEditing(with rect: CGRect) {
        let frames = resolvedScreenFrames()
        let screenIndex = frames.firstIndex(where: { $0.contains(CGPoint(x: rect.midX, y: rect.midY)) }) ?? 0
        if screenIndex < frames.count {
            activeScreenFrame = frames[screenIndex]
        }
        selectionRect = rect
        hoveredWindowRect = nil
        phase = .editing(screenIndex: screenIndex)
        hintState.hintText = ScreenshotTranslateSupport.editingHintCopy

        if screenIndex < panels.count {
            panels[screenIndex].makeKeyAndOrderFront(nil)
        }
        mountToolbar(onScreenIndex: screenIndex)
        syncToolbarAndCanvases()
        repositionToolbar()
        syncHintViewsForEditing()
    }

    private func mountToolbar(onScreenIndex screenIndex: Int) {
        toolbarHostingView?.removeFromSuperview()
        toolbarHostingView = nil
        colorPaletteHostingView?.removeFromSuperview()
        colorPaletteHostingView = nil
        guard screenIndex < canvases.count else { return }
        let canvas = canvases[screenIndex]
        let view = ScreenshotAnnotationToolbarView(
            state: toolbarState,
            onSelectTool: { [weak self] tool in self?.selectTool(tool) },
            onUndo: { [weak self] in self?.undoLastAnnotation() },
            onRedo: { [weak self] in self?.redoLastAnnotation() },
            onClear: { [weak self] in self?.clearAnnotations() },
            onCancel: { [weak self] in self?.finish(.cancelled) },
            onSave: { [weak self] in self?.confirmSelection(action: .saveImage) },
            onCopy: { [weak self] in self?.confirmSelection(action: .copyImage) },
            onExtractText: { [weak self] in self?.confirmSelection(action: .extractText) },
            onAnalyzeIntent: { [weak self] in self?.confirmSelection(action: .analyzeIntent) },
            onTranslate: { [weak self] in self?.confirmSelection(action: .translate) }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.layoutSubtreeIfNeeded()
        cachedToolbarSize = hosting.fittingSize
        hosting.frame = CGRect(origin: .zero, size: cachedToolbarSize)
        canvas.addSubview(hosting)
        toolbarHostingView = hosting

        let paletteView = ScreenshotAnnotationColorPaletteView(
            state: toolbarState,
            onSelectColor: { [weak self] color in self?.selectColor(color) }
        )
        let paletteHosting = NSHostingView(rootView: paletteView)
        paletteHosting.layoutSubtreeIfNeeded()
        cachedColorPaletteSize = paletteHosting.fittingSize
        paletteHosting.frame = CGRect(origin: .zero, size: cachedColorPaletteSize)
        paletteHosting.isHidden = !toolbarState.showsColorPalette
        canvas.addSubview(paletteHosting)
        colorPaletteHostingView = paletteHosting
    }

    private func repositionToolbar() {
        guard case .editing(let screenIndex) = phase,
              screenIndex < canvases.count,
              let hosting = toolbarHostingView else {
            return
        }
        let canvas = canvases[screenIndex]
        guard let window = canvas.window else { return }
        let localSelection = window.convertFromScreen(selectionRect)
        let size = cachedToolbarSize.width > 0 ? cachedToolbarSize : hosting.fittingSize
        if cachedToolbarSize.width <= 0 {
            cachedToolbarSize = size
        }
        let origin = ScreenshotToolbarPlacement.origin(
            for: localSelection,
            toolbarSize: size,
            in: canvas.bounds
        )
        let frame = CGRect(origin: origin, size: size)
        if hosting.frame != frame {
            hosting.frame = frame
        }
        canvas.toolbarFrameInLocal = frame
        repositionColorPalette(toolbarFrame: frame, localSelection: localSelection, in: canvas.bounds)
    }

    private func repositionColorPalette(
        toolbarFrame: CGRect? = nil,
        localSelection: CGRect? = nil,
        in containerBounds: CGRect? = nil
    ) {
        guard case .editing(let screenIndex) = phase,
              screenIndex < canvases.count,
              let palette = colorPaletteHostingView else {
            return
        }
        let shouldShow = toolbarState.showsColorPalette
        if palette.isHidden == shouldShow {
            palette.isHidden = !shouldShow
        }
        guard shouldShow, let toolbar = toolbarHostingView else { return }
        let canvas = canvases[screenIndex]
        guard let window = canvas.window else { return }
        let resolvedToolbarFrame = toolbarFrame ?? toolbar.frame
        let resolvedSelection = localSelection ?? window.convertFromScreen(selectionRect)
        let resolvedBounds = containerBounds ?? canvas.bounds
        let size = cachedColorPaletteSize.width > 0 ? cachedColorPaletteSize : palette.fittingSize
        if cachedColorPaletteSize.width <= 0 {
            cachedColorPaletteSize = size
        }
        let origin = ScreenshotColorPalettePlacement.origin(
            forToolbarFrame: resolvedToolbarFrame,
            paletteSize: size,
            selectionRect: resolvedSelection,
            in: resolvedBounds
        )
        let frame = CGRect(origin: origin, size: size)
        if palette.frame != frame {
            palette.frame = frame
        }
    }

    private func selectTool(_ tool: ScreenshotAnnotationTool) {
        if activeTextEditor != nil && tool != .text {
            commitActiveTextEditor()
        }
        toolbarState.activeTool = tool
        repositionColorPalette()
    }

    private func selectColor(_ color: ScreenshotAnnotationColor) {
        toolbarState.activeColor = color
        if let editor = activeTextEditor {
            editor.updateColor(color)
        }
    }

    private func undoLastAnnotation() {
        if activeTextEditor != nil {
            discardActiveTextEditor()
            return
        }
        guard let removed = annotations.popLast() else { return }
        redoStack.append(removed)
        syncToolbarAndCanvases()
    }

    private func redoLastAnnotation() {
        guard activeTextEditor == nil, let restored = redoStack.popLast() else { return }
        annotations.append(restored)
        syncToolbarAndCanvases()
    }

    private func clearAnnotations() {
        discardActiveTextEditor()
        annotations.removeAll()
        redoStack.removeAll()
        draftAnnotation = nil
        syncToolbarAndCanvases()
    }

    private func openInlineTextEditor(
        at screenPoint: CGPoint,
        initialText: String = "",
        existingID: UUID? = nil,
        color: ScreenshotAnnotationColor? = nil
    ) {
        guard case .editing(let screenIndex) = phase,
              screenIndex < canvases.count,
              screenIndex < panels.count else {
            return
        }
        let canvas = canvases[screenIndex]
        let panel = panels[screenIndex]
        let chosenColor = color ?? toolbarState.activeColor
        let anchor = CGPoint(
            x: min(max(screenPoint.x, selectionRect.minX + 4), max(selectionRect.minX + 4, selectionRect.maxX - 90)),
            y: min(max(screenPoint.y, selectionRect.minY + 26), selectionRect.maxY - 4)
        )

        if !didActivateForTextEditing {
            let currentFront = NSWorkspace.shared.frontmostApplication
            if currentFront?.bundleIdentifier != Bundle.main.bundleIdentifier {
                previousFrontmostApplication = currentFront
            }
            NSApp.activate(ignoringOtherApps: true)
            didActivateForTextEditing = true
        }
        panel.makeKeyAndOrderFront(nil)

        let box = InlineAnnotationEditorBox(
            canvas: canvas,
            topLeftInScreen: anchor,
            initialText: initialText,
            editingExistingID: existingID,
            color: chosenColor,
            fontSize: ScreenshotAnnotationRenderer.defaultTextFontSize,
            selectionRectProvider: { [weak self] in self?.selectionRect ?? .zero },
            onCommit: { [weak self] in
                self?.commitActiveTextEditor()
            }
        )
        activeTextEditor = box
        canvas.editingTextItemID = existingID
        toolbarState.isEditingText = true
        repositionColorPalette()
        panel.makeFirstResponder(box.textView)
        box.textView.setSelectedRange(NSRange(location: (box.textView.string as NSString).length, length: 0))
    }

    private func openInlineTextEditor(forExistingID id: UUID) {
        guard let item = annotations.first(where: { $0.id == id }),
              case .text(let topLeft, let text, _) = item.kind else {
            return
        }
        toolbarState.activeColor = item.color
        openInlineTextEditor(at: topLeft, initialText: text, existingID: id, color: item.color)
    }

    private func commitActiveTextEditor() {
        guard let editor = activeTextEditor else { return }
        let rawText = editor.textView.string
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let anchor = editor.topLeftInScreen
        let existingID = editor.editingExistingID
        let color = editor.color
        let fontSize = editor.fontSize

        editor.removeFromSuperview()
        activeTextEditor = nil
        toolbarState.isEditingText = false
        for canvas in canvases {
            canvas.editingTextItemID = nil
        }

        if let existingID {
            if let index = annotations.firstIndex(where: { $0.id == existingID }) {
                if trimmed.isEmpty {
                    annotations.remove(at: index)
                } else {
                    annotations[index] = ScreenshotAnnotationItem(
                        id: existingID,
                        kind: .text(topLeft: anchor, text: rawText, fontSize: fontSize),
                        color: color
                    )
                }
                redoStack.removeAll()
            }
        } else if !trimmed.isEmpty {
            redoStack.removeAll()
            annotations.append(
                ScreenshotAnnotationItem(
                    kind: .text(topLeft: anchor, text: rawText, fontSize: fontSize),
                    color: color
                )
            )
        }
        syncToolbarAndCanvases()
        repositionColorPalette()
    }

    private func discardActiveTextEditor() {
        guard let editor = activeTextEditor else { return }
        editor.removeFromSuperview()
        activeTextEditor = nil
        toolbarState.isEditingText = false
        for canvas in canvases {
            canvas.editingTextItemID = nil
        }
        repositionColorPalette()
    }

    private func hitTestTextAnnotation(at screenPoint: CGPoint) -> UUID? {
        hitTestTextAnnotationItem(at: screenPoint)?.id
    }

    private func hitTestTextAnnotationItem(at screenPoint: CGPoint) -> ScreenshotAnnotationItem? {
        let localPoint = CGPoint(
            x: screenPoint.x - selectionRect.minX,
            y: screenPoint.y - selectionRect.minY
        )
        for item in annotations.reversed() {
            guard case .text(let topLeft, let text, let fontSize) = item.kind else { continue }
            let localTopLeft = CGPoint(
                x: topLeft.x - selectionRect.minX,
                y: topLeft.y - selectionRect.minY
            )
            let badgeRect = ScreenshotAnnotationRenderer.textBadgeRect(
                topLeft: localTopLeft,
                text: text,
                fontSize: fontSize,
                containerWidth: selectionRect.width
            )
            if badgeRect.insetBy(dx: -4, dy: -4).contains(localPoint) {
                return item
            }
        }
        return nil
    }

    private func handleEscapeKey() {
        if activeTextEditor != nil {
            commitActiveTextEditor()
            return
        }
        finish(.cancelled)
    }

    private func handleLocalKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String
    ) -> Bool {
        if activeTextEditor != nil {
            return false
        }
        if keyCode == KeyboardShortcutSpec.KeyCode.escape {
            finish(.cancelled)
            return true
        }
        guard case .editing = phase else {
            return false
        }
        if modifiers == [.command, .shift] {
            switch characters {
            case "z":
                redoLastAnnotation()
                return true
            case "s":
                confirmSelection(action: .saveImageAs)
                return true
            default:
                return false
            }
        }
        if modifiers == .command {
            if keyCode == 36 || keyCode == 76 {
                confirmSelection(action: .translate)
                return true
            }
            switch characters {
            case "z":
                undoLastAnnotation()
                return true
            case "e":
                confirmSelection(action: .extractText)
                return true
            case "i":
                confirmSelection(action: .analyzeIntent)
                return true
            case "c":
                confirmSelection(action: .copyImage)
                return true
            case "s":
                confirmSelection(action: .saveImage)
                return true
            default:
                return false
            }
        }
        if modifiers.isEmpty {
            if keyCode == 36 || keyCode == 76 {
                let defaultAction: ScreenshotSelectionAction = annotations.isEmpty ? .translate : .copyImage
                confirmSelection(action: defaultAction)
                return true
            }
            switch characters {
            case "r":
                selectTool(toolbarState.activeTool == .rectangle ? .none : .rectangle)
                return true
            case "a":
                selectTool(toolbarState.activeTool == .arrow ? .none : .arrow)
                return true
            case "t":
                selectTool(toolbarState.activeTool == .text ? .none : .text)
                return true
            default:
                return false
            }
        }
        return false
    }

    private func confirmSelection(action: ScreenshotSelectionAction) {
        guard case .editing = phase else { return }
        commitActiveTextEditor()
        let rect = selectionRect
        let offset = CGPoint(x: -rect.minX, y: -rect.minY)
        let localAnnotations = annotations.map { $0.translated(by: offset) }
        let result = ScreenshotSelectionResult(
            rect: rect,
            annotations: localAnnotations,
            action: action
        )
        finish(.completed(result))
    }

    // MARK: - Helpers & Sync

    private func resolvedScreenFrames() -> [CGRect] {
        if !cachedScreenFrames.isEmpty {
            return cachedScreenFrames
        }
        return screensProvider().map(\.frame)
    }

    private func resolveWindowCandidate(at location: CGPoint, screenFrame: CGRect?) -> CGRect? {
        guard !windowCandidates.isEmpty else { return nil }
        return ScreenshotWindowHitTester.hitTest(
            at: location,
            candidates: windowCandidates,
            screenFrame: screenFrame,
            fallbackToScreen: true
        )
    }

    private func updateHoveredWindow(at location: CGPoint) {
        let screenFrame = RegionCaptureGeometry.owningScreenFrame(for: location, in: resolvedScreenFrames())
        let next = resolveWindowCandidate(at: location, screenFrame: screenFrame)
        guard hoveredWindowRect != next else { return }
        hoveredWindowRect = next
        updatePickingCanvases()
    }

    private func activeResizeHandle(at location: CGPoint, allowMove: Bool) -> SelectionResizeHandle? {
        guard let handle = ScreenshotSelectionResizer.hitTest(
            point: location,
            rect: selectionRect,
            allowMove: allowMove
        ) else {
            return nil
        }
        if selectionRect.width < 48 || selectionRect.height < 48 {
            switch handle {
            case .top, .right, .bottom, .left:
                return nil
            case .topLeft, .topRight, .bottomRight, .bottomLeft, .move:
                return handle
            }
        }
        return handle
    }

    private func applyEditingCursor(_ kind: EditingCursorKind) {
        guard lastAppliedCursorKind != kind else { return }
        lastAppliedCursorKind = kind
        switch kind {
        case .arrow:
            NSCursor.arrow.set()
        case .iBeam:
            NSCursor.iBeam.set()
        case .openHand:
            NSCursor.openHand.set()
        case .closedHand:
            NSCursor.closedHand.set()
        case .crosshair:
            NSCursor.crosshair.set()
        case .resizeLR:
            NSCursor.resizeLeftRight.set()
        case .resizeUD:
            NSCursor.resizeUpDown.set()
        case .resizeNWSE:
            NSCursor.frameResize(position: .topLeft, directions: .all).set()
        case .resizeNESW:
            NSCursor.frameResize(position: .topRight, directions: .all).set()
        }
    }

    private func updateCursorForEditing(at location: CGPoint) {
        for hint in hintViews where !hint.isHidden {
            guard let window = hint.window else { continue }
            let local = window.convertFromScreen(CGRect(origin: location, size: .zero)).origin
            if hint.bounds.contains(hint.convert(local, from: nil)) {
                applyEditingCursor(.arrow)
                return
            }
        }
        if let palette = colorPaletteHostingView, !palette.isHidden, let window = palette.window {
            let local = window.convertFromScreen(CGRect(origin: location, size: .zero)).origin
            if palette.bounds.contains(palette.convert(local, from: nil)) {
                applyEditingCursor(.arrow)
                return
            }
        }
        if let toolbar = toolbarHostingView, let window = toolbar.window {
            let local = window.convertFromScreen(CGRect(origin: location, size: .zero)).origin
            if toolbar.bounds.contains(toolbar.convert(local, from: nil)) {
                applyEditingCursor(.arrow)
                return
            }
        }
        if let editor = activeTextEditor, let window = editor.containerView.window {
            let local = window.convertFromScreen(CGRect(origin: location, size: .zero)).origin
            if editor.containerView.bounds.contains(editor.containerView.convert(local, from: nil)) {
                applyEditingCursor(.iBeam)
                return
            }
        }
        if let handle = activeResizeHandle(at: location, allowMove: false) {
            switch handle {
            case .left, .right:
                applyEditingCursor(.resizeLR)
            case .top, .bottom:
                applyEditingCursor(.resizeUD)
            case .topLeft, .bottomRight:
                applyEditingCursor(.resizeNWSE)
            case .topRight, .bottomLeft:
                applyEditingCursor(.resizeNESW)
            case .move:
                applyEditingCursor(.openHand)
            }
            return
        }
        if selectionRect.contains(location) {
            switch toolbarState.activeTool {
            case .none:
                applyEditingCursor(.openHand)
            case .rectangle, .arrow:
                applyEditingCursor(.crosshair)
            case .text:
                applyEditingCursor(.iBeam)
            }
        } else {
            applyEditingCursor(.arrow)
        }
    }

    private func syncHintViewsForEditing() {
        guard case .editing(let screenIndex) = phase else { return }
        for (index, hint) in hintViews.enumerated() {
            guard index == screenIndex,
                  index < canvases.count,
                  let window = canvases[index].window else {
                hint.isHidden = true
                continue
            }
            let localSelection = window.convertFromScreen(selectionRect)
            let hintFrame = hint.frame
            let collidesWithSelection = hintFrame.width > 0
                && localSelection.maxY >= hintFrame.minY - 12
                && localSelection.minY <= hintFrame.maxY + 12
            hint.isHidden = collidesWithSelection
        }
    }

    private func clampedPreviewRect() -> CGRect {
        guard drag.isDragging else { return .zero }
        let raw = drag.screenRect
        guard let activeScreenFrame else { return raw }
        return raw.intersection(activeScreenFrame)
    }

    private func updatePickingCanvases() {
        let rect = clampedPreviewRect()
        let hideHints = drag.isDragging
        for hint in hintViews where hint.isHidden != hideHints {
            hint.isHidden = hideHints
        }
        for (index, canvas) in canvases.enumerated() {
            let screenFrame = panels[index].frame
            canvas.isEditingMode = false
            if rect.width > 0, rect.height > 0 {
                canvas.hoveredWindowRectInScreen = nil
                if screenFrame.intersects(rect) || canvas.selectionRectInScreen != .zero {
                    canvas.selectionRectInScreen = rect
                }
            } else {
                canvas.selectionRectInScreen = .zero
                if let hovered = hoveredWindowRect, screenFrame.intersects(hovered) {
                    canvas.hoveredWindowRectInScreen = hovered
                } else {
                    canvas.hoveredWindowRectInScreen = nil
                }
            }
        }
    }

    private func syncDraftAnnotationOnly() {
        for (index, canvas) in canvases.enumerated() {
            let screenFrame = panels[index].frame
            let isTargetScreen = screenFrame.intersects(selectionRect)
            canvas.draftAnnotationInScreen = isTargetScreen ? draftAnnotation : nil
        }
    }

    private func syncToolbarAndCanvases() {
        let canUndo = !annotations.isEmpty
        let canRedo = !redoStack.isEmpty
        let count = annotations.count
        if toolbarState.canUndo != canUndo {
            toolbarState.canUndo = canUndo
        }
        if toolbarState.canRedo != canRedo {
            toolbarState.canRedo = canRedo
        }
        if toolbarState.annotationCount != count {
            toolbarState.annotationCount = count
        }
        for (index, canvas) in canvases.enumerated() {
            let screenFrame = panels[index].frame
            let isTargetScreen = screenFrame.intersects(selectionRect)
            canvas.isEditingMode = isTargetScreen
            canvas.hoveredWindowRectInScreen = nil
            canvas.selectionRectInScreen = isTargetScreen ? selectionRect : .zero
            canvas.annotationsInScreen = isTargetScreen ? annotations : []
            canvas.draftAnnotationInScreen = isTargetScreen ? draftAnnotation : nil
        }
    }

    private func clampPoint(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, rect.minX), rect.maxX),
            y: min(max(point.y, rect.minY), rect.maxY)
        )
    }

    private func finish(_ outcome: RegionSelectionOutcome) {
        guard continuation != nil else {
            hideOverlay()
            return
        }
        let pending = continuation
        continuation = nil
        hideOverlay()
        pending?.resume(returning: outcome)
    }

    private func resetEditingState() {
        discardActiveTextEditor()
        toolbarHostingView?.removeFromSuperview()
        toolbarHostingView = nil
        colorPaletteHostingView?.removeFromSuperview()
        colorPaletteHostingView = nil
        cachedToolbarSize = .zero
        cachedColorPaletteSize = .zero
        drag.cancel()
        dragInteraction = .none
        pointerOwner = .none
        lastAppliedCursorKind = nil
        pendingLiveDragLocation = nil
        liveDragFlushScheduled = false
        activeScreenFrame = nil
        windowCandidates = []
        hoveredWindowRect = nil
        selectionRect = .zero
        annotations = []
        redoStack = []
        draftAnnotation = nil
        hintState.hintText = ScreenshotTranslateSupport.overlayHintCopy
        toolbarState.activeTool = .none
        toolbarState.canUndo = false
        toolbarState.canRedo = false
        toolbarState.annotationCount = 0
        toolbarState.isEditingText = false
        phase = .idle
    }

    private func matchingFrozenSnapshot(
        for screen: NSScreen,
        in snapshots: [FrozenDisplaySnapshot]
    ) -> FrozenDisplaySnapshot? {
        guard !snapshots.isEmpty else { return nil }
        let displayID = ScreenCaptureKitRegionCapturer.displayID(of: screen)
        if displayID != 0,
           let byID = snapshots.first(where: { $0.displayID == displayID }) {
            return byID
        }
        return snapshots.first(where: { $0.screenFrame == screen.frame })
    }

    private func hideOverlay() {
        stopMonitors()
        resetEditingState()
        for canvas in canvases {
            canvas.frozenBackdropImage = nil
            canvas.selectionRectInScreen = .zero
            canvas.hoveredWindowRectInScreen = nil
            canvas.isEditingMode = false
            canvas.toolbarFrameInLocal = nil
            canvas.annotationsInScreen = []
            canvas.draftAnnotationInScreen = nil
            canvas.editingTextItemID = nil
        }
        for hint in hintViews {
            hint.isHidden = false
        }
        for panel in panels {
            panel.orderOut(nil)
        }
        if didPushCursor {
            NSCursor.pop()
            didPushCursor = false
        }
        if didActivateForTextEditing {
            didActivateForTextEditing = false
            let previousApp = previousFrontmostApplication
            previousFrontmostApplication = nil
            previousApp?.activate()
        } else {
            previousFrontmostApplication = nil
        }
    }

    private func stopMonitors() {
        for monitor in eventMonitors { NSEvent.removeMonitor(monitor) }
        eventMonitors = []
    }

    private static func phase(_ type: NSEvent.EventType) -> SelectionPointerPhase {
        switch type {
        case .leftMouseDown:
            return .down
        case .leftMouseDragged:
            return .dragged
        default:
            return .up
        }
    }
}

@MainActor
@Observable
private final class RegionSelectionHintState {
    var hintText: String = ScreenshotTranslateSupport.overlayHintCopy
}

private struct RegionSelectionHintView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let state: RegionSelectionHintState
    var onCancel: () -> Void

    var body: some View {
        HStack(spacing: GTSpacing.small) {
            Text(state.hintText)
                .font(GTType.body)
                .foregroundStyle(Color.white)
            Button("取消", action: onCancel)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(Color.white)
                .accessibilityLabel("取消截图翻译")
                .accessibilityHint("按下 Esc 或点击取消退出截图区域选择")
        }
        .padding(.horizontal, GTSpacing.medium)
        .padding(.vertical, GTSpacing.xSmall)
        .background(reduceTransparency ? Color.black : Color.black.opacity(0.72))
        .clipShape(RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }
}
