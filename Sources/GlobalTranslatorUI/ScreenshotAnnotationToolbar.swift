import AppKit
import Observation
import SwiftUI
import GlobalTranslatorCore

@MainActor
@Observable
public final class ScreenshotAnnotationToolbarState {
    public var activeTool: ScreenshotAnnotationTool = .none
    public var activeColor: ScreenshotAnnotationColor = .red
    public var canUndo: Bool = false
    public var canRedo: Bool = false
    public var annotationCount: Int = 0
    public var isEditingText: Bool = false

    public var showsColorPalette: Bool {
        activeTool != .none || isEditingText
    }

    public init() {}
}

public enum ScreenshotColorPalettePlacement {
    public static func origin(
        forToolbarFrame toolbarFrame: CGRect,
        paletteSize: CGSize,
        selectionRect: CGRect,
        in containerBounds: CGRect,
        margin: CGFloat = 6
    ) -> CGPoint {
        let safeBounds = containerBounds.insetBy(dx: 8, dy: 8)
        let maxOriginX = max(safeBounds.minX, safeBounds.maxX - paletteSize.width)
        let maxOriginY = max(safeBounds.minY, safeBounds.maxY - paletteSize.height)
        let alignedX = min(max(toolbarFrame.minX, safeBounds.minX), maxOriginX)

        let aboveY = toolbarFrame.maxY + margin
        let belowY = toolbarFrame.minY - paletteSize.height - margin
        let toolbarIsBelowSelection = toolbarFrame.maxY <= selectionRect.minY + 1

        let chosenY: CGFloat
        if toolbarIsBelowSelection {
            if belowY >= safeBounds.minY {
                chosenY = belowY
            } else if aboveY <= maxOriginY {
                chosenY = aboveY
            } else {
                chosenY = safeBounds.minY
            }
        } else {
            if aboveY <= maxOriginY {
                chosenY = aboveY
            } else if belowY >= safeBounds.minY {
                chosenY = belowY
            } else {
                chosenY = maxOriginY
            }
        }
        return CGPoint(x: alignedX, y: min(max(chosenY, safeBounds.minY), maxOriginY))
    }
}

public enum ScreenshotToolbarPlacement {
    public static func origin(
        for selectionRect: CGRect,
        toolbarSize: CGSize,
        in containerBounds: CGRect,
        margin: CGFloat = 8
    ) -> CGPoint {
        let safeBounds = containerBounds.insetBy(dx: margin, dy: margin)
        let maxOriginX = max(safeBounds.minX, safeBounds.maxX - toolbarSize.width)
        let maxOriginY = max(safeBounds.minY, safeBounds.maxY - toolbarSize.height)

        let preferredX = selectionRect.maxX - toolbarSize.width
        let clampedX = min(max(preferredX, safeBounds.minX), maxOriginX)

        let belowY = selectionRect.minY - toolbarSize.height - margin
        let aboveY = selectionRect.maxY + margin
        let insideY = selectionRect.minY + margin

        let chosenY: CGFloat
        if belowY >= safeBounds.minY {
            chosenY = belowY
        } else if aboveY <= maxOriginY {
            chosenY = aboveY
        } else {
            chosenY = insideY
        }
        let clampedY = min(max(chosenY, safeBounds.minY), maxOriginY)
        return CGPoint(x: clampedX, y: clampedY)
    }
}

public enum ScreenshotBadgePlacement {
    public static func origin(
        for selectionRect: CGRect,
        badgeSize: CGSize,
        toolbarFrame: CGRect?,
        in containerBounds: CGRect,
        margin: CGFloat = 6
    ) -> CGPoint {
        let safeBounds = containerBounds.insetBy(dx: 4, dy: 4)
        let maxOriginX = max(safeBounds.minX, safeBounds.maxX - badgeSize.width)
        let maxOriginY = max(safeBounds.minY, safeBounds.maxY - badgeSize.height)

        func clamped(_ candidate: CGPoint) -> CGPoint {
            CGPoint(
                x: min(max(candidate.x, safeBounds.minX), maxOriginX),
                y: min(max(candidate.y, safeBounds.minY), maxOriginY)
            )
        }

        func intersectsToolbar(_ origin: CGPoint) -> Bool {
            guard let toolbarFrame, !toolbarFrame.isNull, !toolbarFrame.isEmpty else {
                return false
            }
            let badgeRect = CGRect(origin: origin, size: badgeSize)
            return badgeRect.intersects(toolbarFrame.insetBy(dx: -4, dy: -4))
        }

        // 1. Top-left outside (diagonal from bottom-right toolbar).
        let topOutsideRaw = CGPoint(x: selectionRect.minX, y: selectionRect.maxY + margin)
        if topOutsideRaw.y + badgeSize.height <= safeBounds.maxY {
            let topOutside = clamped(topOutsideRaw)
            if !intersectsToolbar(topOutside) {
                return topOutside
            }
        }

        // 2. Top-left inside (when selection hugs top edge or toolbar flipped above).
        let topInside = clamped(CGPoint(
            x: selectionRect.minX + margin,
            y: selectionRect.maxY - badgeSize.height - margin
        ))
        if !intersectsToolbar(topInside) {
            return topInside
        }

        // 3. Bottom-left inside fallback.
        let bottomInside = clamped(CGPoint(
            x: selectionRect.minX + margin,
            y: selectionRect.minY + margin
        ))
        if !intersectsToolbar(bottomInside) {
            return bottomInside
        }

        // 4. Bottom-left outside if toolbar is above.
        let bottomOutside = clamped(CGPoint(
            x: selectionRect.minX,
            y: selectionRect.minY - badgeSize.height - margin
        ))
        if !intersectsToolbar(bottomOutside) {
            return bottomOutside
        }

        return topInside
    }
}

struct ScreenshotAnnotationToolbarView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let state: ScreenshotAnnotationToolbarState
    var overrideReduceTransparency: Bool? = nil
    var onSelectTool: (ScreenshotAnnotationTool) -> Void
    var onUndo: () -> Void
    var onRedo: (() -> Void)? = nil
    var onClear: () -> Void
    var onCancel: () -> Void
    var onSave: () -> Void
    var onCopy: () -> Void
    var onExtractText: () -> Void = {}
    var onAnalyzeIntent: () -> Void = {}
    var onTranslate: () -> Void

    private var effectiveReduceTransparency: Bool {
        overrideReduceTransparency ?? reduceTransparency
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.overlay, style: .continuous)
        Group {
            if effectiveReduceTransparency {
                toolbarContent
                    .background(GTColor.panelBackground)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth))
            } else {
                toolbarContent
                    .glassEffect(.regular, in: shape)
            }
        }
        .shadow(color: Color.black.opacity(0.24), radius: 10, x: 0, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("截图标注工具栏")
    }

    private var toolbarContent: some View {
        let hasAnnotations = state.annotationCount > 0
        return HStack(spacing: GTSpacing.xxSmall) {
            toolButton(
                tool: .rectangle,
                title: "矩形框",
                systemImage: "rectangle",
                hint: "在截图内拖拽绘制矩形框 (R)"
            )
            toolButton(
                tool: .arrow,
                title: "箭头",
                systemImage: "arrow.up.right",
                hint: "在截图内拖拽绘制箭头 (A)"
            )
            toolButton(
                tool: .text,
                title: "文字备注",
                systemImage: "t.square",
                hint: "点击截图内任意位置输入文字备注 (T)"
            )

            toolbarDivider

            iconButton(
                systemImage: "arrow.uturn.backward",
                label: "撤销标注",
                hint: "撤销上一条标注 (⌘Z，⇧⌘Z 可重做)",
                isDisabled: !state.canUndo,
                action: onUndo
            )
            if let onRedo {
                iconButton(
                    systemImage: "arrow.uturn.forward",
                    label: "重做标注",
                    hint: "重做上一条撤销的标注 (⇧⌘Z)",
                    isDisabled: !state.canRedo,
                    action: onRedo
                )
            }
            iconButton(
                systemImage: "trash",
                label: "清空标注",
                hint: "清空当前截图的全部标注",
                isDisabled: !hasAnnotations,
                action: onClear
            )

            toolbarDivider

            iconButton(
                systemImage: "xmark",
                label: "取消截图",
                hint: "取消本次截图 (Esc)",
                isDisabled: false,
                action: onCancel
            )
            iconButton(
                systemImage: "square.and.arrow.down",
                label: "保存截图",
                hint: "保存截图到文件夹 (⌘S)，⇧⌘S 另存为",
                isDisabled: false,
                action: onSave
            )

            actionPillButton(
                title: "复制",
                systemImage: "doc.on.doc",
                isPrimary: hasAnnotations,
                hint: hasAnnotations
                    ? "复制带标注截图到剪贴板 (双击 / Enter / ⌘C)"
                    : "复制截图到剪贴板 (双击 / ⌘C)",
                action: onCopy
            )
            actionPillButton(
                title: "提取文字",
                systemImage: "text.viewfinder",
                isPrimary: false,
                hint: "仅识别并提取原图文字到剪贴板 (⌘E)",
                action: onExtractText
            )
            actionPillButton(
                title: "意图理解",
                systemImage: "bubble.left.and.text.bubble.right",
                isPrimary: false,
                hint: "识别聊天截图上下文，推断对方意图并生成回复建议 (⌘I)",
                action: onAnalyzeIntent
            )
            actionPillButton(
                title: "翻译",
                systemImage: "character.book.closed",
                isPrimary: !hasAnnotations,
                hint: hasAnnotations
                    ? "识别原图文字并翻译 (⌘↩)"
                    : "识别并翻译选中区域文字 (Enter)",
                action: onTranslate
            )
        }
        .padding(.horizontal, GTSpacing.xSmall)
        .padding(.vertical, 6)
        .fixedSize()
    }

    private var toolbarDivider: some View {
        Rectangle()
            .fill(GTColor.hairline)
            .frame(width: 1, height: 18)
            .padding(.horizontal, 2)
    }

    private func toolButton(
        tool: ScreenshotAnnotationTool,
        title: String,
        systemImage: String,
        hint: String
    ) -> some View {
        let isSelected = state.activeTool == tool
        return ToolbarInteractiveButton(
            reduceMotion: reduceMotion,
            pressedScale: 0.95,
            action: { onSelectTool(state.activeTool == tool ? .none : tool) }
        ) { isHovered in
            Image(systemName: systemImage)
                .font(GTType.secondary.weight(.semibold))
                .foregroundStyle(isSelected ? GTColor.selectedSegmentText : GTColor.primaryText)
                .frame(minWidth: 30, minHeight: 28)
                .background(
                    RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                        .fill(isSelected ? GTColor.accent : (isHovered ? GTColor.hoverFill : Color.clear))
                )
        }
        .help("\(title) — \(hint)")
        .accessibilityLabel(title)
        .accessibilityValue(isSelected ? "已选中" : "未选中")
        .accessibilityHint(hint)
    }

    private func iconButton(
        systemImage: String,
        label: String,
        hint: String,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        ToolbarInteractiveButton(
            reduceMotion: reduceMotion,
            isDisabled: isDisabled,
            pressedScale: 0.95,
            action: action
        ) { isHovered in
            Image(systemName: systemImage)
                .font(GTType.secondary.weight(.medium))
                .foregroundStyle(isDisabled ? GTColor.secondaryText.opacity(0.42) : GTColor.primaryText)
                .frame(minWidth: 28, minHeight: 28)
                .background(
                    RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                        .fill(isHovered && !isDisabled ? GTColor.hoverFill : Color.clear)
                )
        }
        .disabled(isDisabled)
        .help(hint)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
    }

    private func actionPillButton(
        title: String,
        systemImage: String,
        isPrimary: Bool,
        hint: String,
        action: @escaping () -> Void
    ) -> some View {
        ToolbarInteractiveButton(
            reduceMotion: reduceMotion,
            pressedScale: 0.97,
            action: action
        ) { isHovered in
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(GTType.caption.weight(.semibold))
                Text(title)
                    .font(GTType.secondary.weight(.semibold))
            }
            .foregroundStyle(isPrimary ? GTColor.selectedSegmentText : GTColor.primaryText)
            .padding(.horizontal, 10)
            .padding(.vertical, GTSpacing.xxSmall)
            .frame(minHeight: 28)
            .background(
                RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                    .fill(
                        isPrimary
                            ? GTColor.accent.opacity(isHovered ? 0.88 : 1.0)
                            : (isHovered
                                ? GTColor.hoverFill
                                : (effectiveReduceTransparency ? GTColor.sectionFill : GTColor.cardSurface))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                    .strokeBorder(isPrimary ? Color.clear : GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth)
            )
        }
        .help(hint)
        .accessibilityLabel(title)
        .accessibilityHint(hint)
    }
}

struct ScreenshotAnnotationColorPaletteView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let state: ScreenshotAnnotationToolbarState
    var overrideReduceTransparency: Bool? = nil
    var onSelectColor: (ScreenshotAnnotationColor) -> Void

    private var effectiveReduceTransparency: Bool {
        overrideReduceTransparency ?? reduceTransparency
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.overlay, style: .continuous)
        Group {
            if effectiveReduceTransparency {
                paletteContent
                    .background(GTColor.panelBackground)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth))
            } else {
                paletteContent
                    .glassEffect(.regular, in: shape)
            }
        }
        .shadow(color: Color.black.opacity(0.22), radius: 8, x: 0, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("标注颜色")
    }

    private var paletteContent: some View {
        HStack(spacing: 4) {
            ForEach(ScreenshotAnnotationColor.allCases, id: \.self) { color in
                colorButton(color)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .fixedSize()
    }

    private func colorButton(_ color: ScreenshotAnnotationColor) -> some View {
        let isSelected = state.activeColor == color
        let nsColor = ScreenshotAnnotationRenderer.nsColor(for: color)
        let checkmarkColor: Color = switch color {
        case .yellow, .green:
            Color.black.opacity(0.85)
        case .red, .blue:
            Color.white
        }
        return ToolbarInteractiveButton(
            reduceMotion: reduceMotion,
            pressedScale: 0.94,
            action: { onSelectColor(color) }
        ) { isHovered in
            ZStack {
                if isSelected {
                    Circle()
                        .strokeBorder(GTColor.primaryText.opacity(0.85), lineWidth: 1.75)
                        .frame(width: 22, height: 22)
                } else if isHovered {
                    Circle()
                        .fill(GTColor.hoverFill)
                        .frame(width: 22, height: 22)
                }
                Circle()
                    .fill(Color(nsColor: nsColor))
                    .frame(width: 16, height: 16)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.black.opacity(0.18), lineWidth: 0.75)
                    )
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(checkmarkColor)
                }
            }
            .frame(width: 26, height: 26)
        }
        .help("\(color.accessibilityName)标注")
        .accessibilityLabel("\(color.accessibilityName)标注")
        .accessibilityValue(isSelected ? "已选中" : "未选中")
    }
}

private struct ToolbarInteractiveButton<Content: View>: View {
    let reduceMotion: Bool
    var isDisabled: Bool = false
    var pressedScale: CGFloat = 0.96
    let action: () -> Void
    @ViewBuilder let content: (_ isHovered: Bool) -> Content

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            content(isHovered)
                .contentShape(Rectangle())
        }
        .buttonStyle(
            ToolbarInteractiveButtonStyle(
                reduceMotion: reduceMotion,
                isDisabled: isDisabled,
                pressedScale: pressedScale
            )
        )
        .onHover { isHovered = $0 }
    }
}

private struct ToolbarInteractiveButtonStyle: ButtonStyle {
    let reduceMotion: Bool
    let isDisabled: Bool
    let pressedScale: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !isDisabled
        configuration.label
            .scaleEffect(pressed && !reduceMotion ? pressedScale : 1.0)
            .animation(
                reduceMotion ? nil : .easeOut(duration: 0.08),
                value: pressed
            )
    }
}
