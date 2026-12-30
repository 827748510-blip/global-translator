import CoreGraphics
import Foundation

public enum ScreenshotAnnotationTool: String, CaseIterable, Equatable, Sendable {
    case none
    case rectangle
    case arrow
    case text
}

public enum ScreenshotAnnotationColor: String, CaseIterable, Equatable, Sendable {
    case red
    case yellow
    case blue
    case green

    public var rgba: (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        switch self {
        case .red:
            return (0.96, 0.25, 0.22, 1.0)
        case .yellow:
            return (0.98, 0.78, 0.14, 1.0)
        case .blue:
            return (0.20, 0.56, 0.98, 1.0)
        case .green:
            return (0.18, 0.78, 0.42, 1.0)
        }
    }

    public var accessibilityName: String {
        switch self {
        case .red:
            return "红色"
        case .yellow:
            return "黄色"
        case .blue:
            return "蓝色"
        case .green:
            return "绿色"
        }
    }
}

public struct ScreenshotAnnotationItem: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case rectangle(rect: CGRect, lineWidth: CGFloat)
        case arrow(start: CGPoint, end: CGPoint, lineWidth: CGFloat)
        case text(topLeft: CGPoint, text: String, fontSize: CGFloat)
    }

    public let id: UUID
    public let kind: Kind
    public let color: ScreenshotAnnotationColor

    public init(id: UUID = UUID(), kind: Kind, color: ScreenshotAnnotationColor) {
        self.id = id
        self.kind = kind
        self.color = color
    }

    public func translated(by offset: CGPoint) -> ScreenshotAnnotationItem {
        let shifted: Kind
        switch kind {
        case .rectangle(let rect, let lineWidth):
            shifted = .rectangle(rect: rect.offsetBy(dx: offset.x, dy: offset.y), lineWidth: lineWidth)
        case .arrow(let start, let end, let lineWidth):
            shifted = .arrow(
                start: CGPoint(x: start.x + offset.x, y: start.y + offset.y),
                end: CGPoint(x: end.x + offset.x, y: end.y + offset.y),
                lineWidth: lineWidth
            )
        case .text(let topLeft, let text, let fontSize):
            shifted = .text(
                topLeft: CGPoint(x: topLeft.x + offset.x, y: topLeft.y + offset.y),
                text: text,
                fontSize: fontSize
            )
        }
        return ScreenshotAnnotationItem(id: id, kind: shifted, color: color)
    }
}

public enum ScreenshotSelectionAction: String, Equatable, Sendable {
    case translate
    case extractText
    case analyzeIntent
    case copyImage
    case saveImage
    case saveImageAs
}

public struct ScreenshotSelectionResult: Equatable, Sendable {
    public let rect: CGRect
    public let annotations: [ScreenshotAnnotationItem]
    public let action: ScreenshotSelectionAction

    public init(
        rect: CGRect,
        annotations: [ScreenshotAnnotationItem] = [],
        action: ScreenshotSelectionAction = .translate
    ) {
        self.rect = rect
        self.annotations = annotations
        self.action = action
    }
}

public struct ScreenshotWindowCandidate: Equatable, Sendable {
    public let windowID: UInt32
    public let ownerPID: Int32
    public let frame: CGRect

    public init(windowID: UInt32, ownerPID: Int32, frame: CGRect) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.frame = frame
    }
}

public enum ScreenshotWindowHitTester {
    public static func hitTest(
        at point: CGPoint,
        candidates: [ScreenshotWindowCandidate],
        screenFrame: CGRect?,
        fallbackToScreen: Bool = true
    ) -> CGRect? {
        for candidate in candidates where candidate.frame.contains(point) {
            let clamped = screenFrame.map { $0.intersection(candidate.frame) } ?? candidate.frame
            if !clamped.isNull, !clamped.isEmpty, ScreenshotTranslateSupport.isUsableRegion(clamped) {
                return clamped
            }
        }
        if fallbackToScreen, let screenFrame, ScreenshotTranslateSupport.isUsableRegion(screenFrame) {
            return screenFrame
        }
        return nil
    }
}

public enum SelectionResizeHandle: CaseIterable, Equatable, Sendable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left
    case move
}

public enum ScreenshotSelectionResizer {
    public static let resizableHandles: [SelectionResizeHandle] = [
        .topLeft, .top, .topRight, .right, .bottomRight, .bottom, .bottomLeft, .left
    ]

    public static func handlePoints(for rect: CGRect) -> [(SelectionResizeHandle, CGPoint)] {
        [
            (.topLeft, CGPoint(x: rect.minX, y: rect.maxY)),
            (.top, CGPoint(x: rect.midX, y: rect.maxY)),
            (.topRight, CGPoint(x: rect.maxX, y: rect.maxY)),
            (.right, CGPoint(x: rect.maxX, y: rect.midY)),
            (.bottomRight, CGPoint(x: rect.maxX, y: rect.minY)),
            (.bottom, CGPoint(x: rect.midX, y: rect.minY)),
            (.bottomLeft, CGPoint(x: rect.minX, y: rect.minY)),
            (.left, CGPoint(x: rect.minX, y: rect.midY))
        ]
    }

    public static func hitTest(
        point: CGPoint,
        rect: CGRect,
        allowMove: Bool,
        cornerRadius: CGFloat = 10,
        edgeTolerance: CGFloat = 7
    ) -> SelectionResizeHandle? {
        let cornerHits: [(SelectionResizeHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: rect.minX, y: rect.maxY)),
            (.topRight, CGPoint(x: rect.maxX, y: rect.maxY)),
            (.bottomRight, CGPoint(x: rect.maxX, y: rect.minY)),
            (.bottomLeft, CGPoint(x: rect.minX, y: rect.minY))
        ]
        for (handle, anchor) in cornerHits where hypot(point.x - anchor.x, point.y - anchor.y) <= cornerRadius {
            return handle
        }

        let inHorizontalBand = point.x >= rect.minX - edgeTolerance && point.x <= rect.maxX + edgeTolerance
        let inVerticalBand = point.y >= rect.minY - edgeTolerance && point.y <= rect.maxY + edgeTolerance

        if inHorizontalBand && abs(point.y - rect.maxY) <= edgeTolerance {
            return .top
        }
        if inHorizontalBand && abs(point.y - rect.minY) <= edgeTolerance {
            return .bottom
        }
        if inVerticalBand && abs(point.x - rect.minX) <= edgeTolerance {
            return .left
        }
        if inVerticalBand && abs(point.x - rect.maxX) <= edgeTolerance {
            return .right
        }
        if allowMove && rect.contains(point) {
            return .move
        }
        return nil
    }

    public static func resized(
        from initial: CGRect,
        handle: SelectionResizeHandle,
        delta: CGSize,
        bounds: CGRect,
        minSize: CGFloat = 16
    ) -> CGRect {
        let clampedBounds = bounds.standardized
        let effectiveMinW = min(max(1, minSize), clampedBounds.width)
        let effectiveMinH = min(max(1, minSize), clampedBounds.height)

        if handle == .move {
            let width = min(initial.width, clampedBounds.width)
            let height = min(initial.height, clampedBounds.height)
            let maxX = clampedBounds.maxX - width
            let maxY = clampedBounds.maxY - height
            let newX = min(max(initial.minX + delta.width, clampedBounds.minX), maxX)
            let newY = min(max(initial.minY + delta.height, clampedBounds.minY), maxY)
            return CGRect(x: newX, y: newY, width: width, height: height)
        }

        var minX = initial.minX
        var maxX = initial.maxX
        var minY = initial.minY
        var maxY = initial.maxY

        switch handle {
        case .topLeft:
            minX += delta.width
            maxY += delta.height
        case .top:
            maxY += delta.height
        case .topRight:
            maxX += delta.width
            maxY += delta.height
        case .right:
            maxX += delta.width
        case .bottomRight:
            maxX += delta.width
            minY += delta.height
        case .bottom:
            minY += delta.height
        case .bottomLeft:
            minX += delta.width
            minY += delta.height
        case .left:
            minX += delta.width
        case .move:
            break
        }

        switch handle {
        case .topLeft, .left, .bottomLeft:
            minX = max(clampedBounds.minX, min(minX, maxX - effectiveMinW))
        case .topRight, .right, .bottomRight:
            maxX = min(clampedBounds.maxX, max(maxX, minX + effectiveMinW))
        case .top, .bottom, .move:
            break
        }

        switch handle {
        case .topLeft, .top, .topRight:
            maxY = min(clampedBounds.maxY, max(maxY, minY + effectiveMinH))
        case .bottomLeft, .bottom, .bottomRight:
            minY = max(clampedBounds.minY, min(minY, maxY - effectiveMinH))
        case .left, .right, .move:
            break
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

public enum ScreenshotArrowGeometry {
    public static func polygonPoints(
        from start: CGPoint,
        to end: CGPoint,
        lineWidth: CGFloat
    ) -> [CGPoint] {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length >= 4 else { return [] }

        let ux = dx / length
        let uy = dy / length
        let px = -uy
        let py = ux

        let headLength = min(max(lineWidth * 3.8, 12), length * 0.45)
        let headHalfWidth = max(lineWidth * 2.1, headLength * 0.46)
        let neckHalfWidth = max(lineWidth * 0.55, 1.5)
        let tailHalfWidth = max(lineWidth * 0.3, 0.9)

        let neck = CGPoint(x: end.x - ux * headLength, y: end.y - uy * headLength)

        return [
            CGPoint(x: start.x + px * tailHalfWidth, y: start.y + py * tailHalfWidth),
            CGPoint(x: neck.x + px * neckHalfWidth, y: neck.y + py * neckHalfWidth),
            CGPoint(x: neck.x + px * headHalfWidth, y: neck.y + py * headHalfWidth),
            end,
            CGPoint(x: neck.x - px * headHalfWidth, y: neck.y - py * headHalfWidth),
            CGPoint(x: neck.x - px * neckHalfWidth, y: neck.y - py * neckHalfWidth),
            CGPoint(x: start.x - px * tailHalfWidth, y: start.y - py * tailHalfWidth)
        ]
    }
}
