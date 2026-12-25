import AppKit
import CoreGraphics
import Foundation
import GlobalTranslatorCore
import Observation
import SwiftUI

public enum ScreenshotTranslatedCopyTarget: Equatable, Sendable {
    case image
    case text
}

public enum ScreenshotTranslatedSaveFeedback: Equatable, Sendable {
    case idle
    case saved
    case failed

    public var title: String {
        switch self {
        case .idle:
            return "保存译图"
        case .saved:
            return "已保存"
        case .failed:
            return "保存失败"
        }
    }
}

@MainActor
public protocol ScreenshotTranslatedImagePresenting: AnyObject {
    var supportsPresentation: Bool { get }
    var isVisible: Bool { get }
    var isModalSavePresented: Bool { get }
    var onCopyImage: (() -> Void)? { get set }
    var onSaveImage: (() -> Void)? { get set }
    var onSaveImageAs: (() -> Void)? { get set }
    var onCopyText: (() -> Void)? { get set }
    var onRevealSavedImage: ((String) -> Void)? { get set }
    var onDismiss: (() -> Void)? { get set }

    func showLoading(originalImage: CGImage, screenFrame: CGRect, statusText: String)
    func showTranslated(
        originalImage: CGImage,
        translatedImage: CGImage,
        originalText: String,
        translatedText: String,
        screenFrame: CGRect,
        savedImagePath: String?,
        statusHint: String?
    )
    func updateSavedImagePath(_ path: String?)
    func updateCopyFeedback(_ feedback: SelectionCopyFeedback, target: ScreenshotTranslatedCopyTarget)
    func updateSaveState(isSaving: Bool, feedback: ScreenshotTranslatedSaveFeedback)
    func setModalSavePresented(_ presented: Bool)
    func dismiss()
    func containsInteraction(at location: CGPoint) -> Bool
}

public extension ScreenshotTranslatedImagePresenting {
    var supportsPresentation: Bool { true }
    var isModalSavePresented: Bool { false }
    func updateSaveState(isSaving _: Bool, feedback _: ScreenshotTranslatedSaveFeedback) {}
    func setModalSavePresented(_: Bool) {}
    func containsInteraction(at _: CGPoint) -> Bool { false }
}

@MainActor
public final class NullScreenshotTranslatedImagePresenter: ScreenshotTranslatedImagePresenting {
    public var supportsPresentation: Bool { false }
    public var isVisible: Bool { false }
    public var isModalSavePresented: Bool { false }
    public var onCopyImage: (() -> Void)?
    public var onSaveImage: (() -> Void)?
    public var onSaveImageAs: (() -> Void)?
    public var onCopyText: (() -> Void)?
    public var onRevealSavedImage: ((String) -> Void)?
    public var onDismiss: (() -> Void)?

    public init() {}

    public func showLoading(originalImage _: CGImage, screenFrame _: CGRect, statusText _: String) {}
    public func showTranslated(
        originalImage _: CGImage,
        translatedImage _: CGImage,
        originalText _: String,
        translatedText _: String,
        screenFrame _: CGRect,
        savedImagePath _: String?,
        statusHint _: String?
    ) {}
    public func updateSavedImagePath(_: String?) {}
    public func updateCopyFeedback(_: SelectionCopyFeedback, target _: ScreenshotTranslatedCopyTarget) {}
    public func updateSaveState(isSaving _: Bool, feedback _: ScreenshotTranslatedSaveFeedback) {}
    public func setModalSavePresented(_: Bool) {}
    public func dismiss() {}
}

public enum ScreenshotTranslatedPanelLayout {
    public static let toolbarReservedHeight: CGFloat = 48
    public static let toolbarSpacing: CGFloat = 8
    public static let minimumToolbarWidth: CGFloat = 520

    public static func panelFrame(
        forScreenFrame screenFrame: CGRect,
        visibleFrame: CGRect,
        toolbarSize: CGSize
    ) -> (panelFrame: CGRect, imageDisplaySize: CGSize) {
        let safe = visibleFrame.insetBy(dx: 12, dy: 12)
        guard screenFrame.width > 0, screenFrame.height > 0, safe.width > 0, safe.height > 0 else {
            return (safe, safe.size)
        }
        let effectiveToolbarHeight = max(toolbarReservedHeight, ceil(toolbarSize.height))
        let effectiveToolbarWidth = max(0, ceil(toolbarSize.width))
        let availableImageHeight = max(1, safe.height - effectiveToolbarHeight - toolbarSpacing)
        let maxImageHeight = safe.height >= effectiveToolbarHeight + toolbarSpacing + 80
            ? max(80, availableImageHeight)
            : availableImageHeight
        let maxImageWidth = max(120, safe.width)
        let scale = min(1.0, min(maxImageWidth / screenFrame.width, maxImageHeight / screenFrame.height))
        let imageSize = CGSize(
            width: max(1, (screenFrame.width * scale).rounded()),
            height: max(1, (screenFrame.height * scale).rounded())
        )
        let panelWidth = max(imageSize.width, min(safe.width, effectiveToolbarWidth))
        let panelHeight = min(safe.height, imageSize.height + toolbarSpacing + effectiveToolbarHeight)

        let preferredX = screenFrame.midX - panelWidth * 0.5
        let clampedX = min(max(preferredX, safe.minX), max(safe.minX, safe.maxX - panelWidth))

        let preferredBottomY = screenFrame.minY - toolbarSpacing - effectiveToolbarHeight
        let maxOriginY = max(safe.minY, safe.maxY - panelHeight)
        let clampedY = min(max(preferredBottomY, safe.minY), maxOriginY)
        return (
            CGRect(x: clampedX, y: clampedY, width: panelWidth, height: panelHeight),
            imageSize
        )
    }

    public static func panelFrame(
        forScreenFrame screenFrame: CGRect,
        visibleFrame: CGRect,
        toolbarWidth: CGFloat = minimumToolbarWidth
    ) -> (panelFrame: CGRect, imageDisplaySize: CGSize) {
        panelFrame(
            forScreenFrame: screenFrame,
            visibleFrame: visibleFrame,
            toolbarSize: CGSize(width: toolbarWidth, height: toolbarReservedHeight)
        )
    }
}

@MainActor
@Observable
final class ScreenshotTranslatedImageState {
    var originalImage: NSImage?
    var translatedImage: NSImage?
    var isLoading = false
    var showOriginal = false
    var statusText: String?
    var statusHint: String?
    var savedImagePath: String?
    var copyImageFeedback: SelectionCopyFeedback = .idle
    var copyTextFeedback: SelectionCopyFeedback = .idle
    var isSavingImage = false
    var saveFeedback: ScreenshotTranslatedSaveFeedback = .idle
    var imageDisplaySize: CGSize = CGSize(width: 320, height: 180)
    var toolbarMaxHintWidth: CGFloat = 460
    var hasText: Bool = false

    var displayedImage: NSImage? {
        if isLoading || showOriginal {
            return originalImage
        }
        return translatedImage ?? originalImage
    }

    var normalizedStatusHint: String? {
        guard let raw = statusHint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }
}

final class ScreenshotTranslatedImagePanel: NSPanel {
    var onEscape: (() -> Void)?
    var onToggleCompare: (() -> Void)?
    var onCopyImage: (() -> Void)?
    var onSaveImage: (() -> Void)?
    var onSaveImageAs: (() -> Void)?
    var onOutsideClick: (() -> Void)?
    var isLoading = false
    var isModalSavePresented = false {
        didSet {
            guard oldValue != isModalSavePresented else { return }
            if isModalSavePresented {
                stopMonitors()
            } else if isVisible {
                startMonitors()
            }
        }
    }
    var activeMonitorCount: Int { eventMonitors.count }
    nonisolated(unsafe) private var eventMonitors: [Any] = []

    override init(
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
        hasShadow = true
        ignoresMouseEvents = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        animationBehavior = .none
    }

    deinit {
        for monitor in eventMonitors { NSEvent.removeMonitor(monitor) }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        guard isVisible, !hasModalSavePanelOpen() else { return }
        onEscape?()
    }

    @MainActor
    func containsOwnedUI(at location: CGPoint, windows: [NSWindow]? = nil) -> Bool {
        if frame.contains(location) { return true }
        let candidateWindows = windows ?? NSApp?.windows ?? []
        return candidateWindows.contains { window in
            guard window.isVisible, window !== self else { return false }
            let owned = window.level == .popUpMenu
                || window.level == .modalPanel
                || window.parent === self
                || window is NSSavePanel
                || window.parent is NSSavePanel
                || window.isSheet
            return owned && window.frame.contains(location)
        }
    }

    @MainActor
    func hasModalSavePanelOpen(windows: [NSWindow]? = nil) -> Bool {
        if isModalSavePresented { return true }
        let candidateWindows = windows ?? NSApp?.windows ?? []
        return candidateWindows.contains { window in
            window.isVisible && (
                window is NSSavePanel
                    || window.parent is NSSavePanel
                    || window.level == .modalPanel
            )
        }
    }

    @MainActor
    @discardableResult
    func handleOutsidePointer(at location: CGPoint, windows: [NSWindow]? = nil) -> Bool {
        guard isVisible,
              !hasModalSavePanelOpen(windows: windows),
              !containsOwnedUI(at: location, windows: windows) else {
            return false
        }
        onOutsideClick?()
        return true
    }

    @MainActor
    @discardableResult
    func handleGlobalEscape(windows: [NSWindow]? = nil) -> Bool {
        guard isVisible, !hasModalSavePanelOpen(windows: windows) else { return false }
        onEscape?()
        return true
    }

    @MainActor
    @discardableResult
    func handleLocalKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String,
        isKeyWindowOverride: Bool? = nil,
        windows: [NSWindow]? = nil
    ) -> Bool {
        guard isVisible, !isModalSavePresented, !hasModalSavePanelOpen(windows: windows) else {
            return false
        }
        if keyCode == KeyboardShortcutSpec.KeyCode.escape {
            onEscape?()
            return true
        }
        let effectiveIsKey = isKeyWindowOverride ?? isKeyWindow
        guard effectiveIsKey, !isLoading else {
            return false
        }
        if keyCode == 49 && modifiers.isEmpty { // Space toggles compare
            onToggleCompare?()
            return true
        }
        if (keyCode == 36 || keyCode == 76) && modifiers.isEmpty { // Enter copies translated image
            onCopyImage?()
            return true
        }
        if modifiers == [.command, .shift], characters == "s" {
            onSaveImageAs?()
            return true
        }
        if modifiers == .command {
            switch characters {
            case "c":
                onCopyImage?()
                return true
            case "s":
                onSaveImage?()
                return true
            default:
                break
            }
        }
        return false
    }

    func startMonitors() {
        guard eventMonitors.isEmpty, !isModalSavePresented else { return }
        var monitors: [Any] = []
        if let globalMouse = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown],
            handler: { [weak self] _ in
                let location = NSEvent.mouseLocation
                guard let self else { return }
                assert(Thread.isMainThread)
                MainActor.assumeIsolated {
                    _ = self.handleOutsidePointer(at: location)
                }
            }
        ) {
            monitors.append(globalMouse)
        }
        if let localMouse = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown],
            handler: { [weak self] event in
                let location = NSEvent.mouseLocation
                guard let self else { return event }
                assert(Thread.isMainThread)
                MainActor.assumeIsolated {
                    _ = self.handleOutsidePointer(at: location)
                }
                return event
            }
        ) {
            monitors.append(localMouse)
        }
        if let localKey = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self else { return event }
            assert(Thread.isMainThread)
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let consumed = MainActor.assumeIsolated { () -> Bool in
                self.handleLocalKeyDown(
                    keyCode: keyCode,
                    modifiers: modifiers,
                    characters: chars
                )
            }
            return consumed ? nil : event
        }) {
            monitors.append(localKey)
        }
        if let globalEsc = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == KeyboardShortcutSpec.KeyCode.escape else { return }
            guard let self else { return }
            assert(Thread.isMainThread)
            MainActor.assumeIsolated {
                _ = self.handleGlobalEscape()
            }
        }) {
            monitors.append(globalEsc)
        }
        eventMonitors = monitors
    }

    func stopMonitors() {
        for monitor in eventMonitors { NSEvent.removeMonitor(monitor) }
        eventMonitors = []
    }
}

private struct ScreenshotTranslatedToolbarButtonStyle: ButtonStyle {
    let reduceMotion: Bool
    let isDisabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !isDisabled
        configuration.label
            .scaleEffect(pressed && !reduceMotion ? 0.97 : 1.0)
            .animation(
                reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.12),
                value: pressed
            )
    }
}

private struct ScreenshotTranslatedToolbarButton<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let label: String
    let hint: String
    var isDisabled: Bool = false
    let action: () -> Void
    @ViewBuilder let content: (_ isHovered: Bool) -> Content

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            content(isHovered && !isDisabled)
                .contentShape(Rectangle())
        }
        .buttonStyle(
            ScreenshotTranslatedToolbarButtonStyle(
                reduceMotion: reduceMotion,
                isDisabled: isDisabled
            )
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
        .onHover { isHovered = $0 }
        .disabled(isDisabled)
        .help(hint)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
    }
}

private struct ScreenshotTranslatedToolbarView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let state: ScreenshotTranslatedImageState
    let onToggleCompare: () -> Void
    let onCopyImage: () -> Void
    let onSaveImage: () -> Void
    let onCopyText: () -> Void
    let onRevealSavedImage: (String) -> Void
    let onDismiss: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: GTRadius.overlay, style: .continuous)
        return Group {
            if reduceTransparency {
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
    }

    private var toolbarContent: some View {
        VStack(alignment: .center, spacing: GTSpacing.xxSmall) {
            HStack(spacing: GTSpacing.xxSmall) {
                if !state.isLoading {
                    toolbarPill(
                        title: state.showOriginal ? "看译图" : "原图对比",
                        systemImage: "arrow.left.arrow.right",
                        isPrimary: false,
                        isActive: state.showOriginal,
                        hint: "切换查看原图与替换翻译图 (Space)",
                        action: onToggleCompare
                    )

                    if state.hasText {
                        let textTitle = state.copyTextFeedback == .idle ? "复制译文" : state.copyTextFeedback.title
                        toolbarPill(
                            title: textTitle,
                            systemImage: state.copyTextFeedback == .copied ? "checkmark" : "text.alignleft",
                            isPrimary: false,
                            isActive: false,
                            isDestructive: state.copyTextFeedback == .failed,
                            hint: "复制翻译后的纯文本",
                            action: onCopyText
                        )
                    }

                    if let savedPath = state.savedImagePath, !savedPath.isEmpty {
                        toolbarPill(
                            title: "访达显示",
                            systemImage: "folder",
                            isPrimary: false,
                            isActive: false,
                            hint: "在访达中定位已保存的图片",
                            action: { onRevealSavedImage(savedPath) }
                        )
                    }

                    saveControl

                    let copyImgTitle = state.copyImageFeedback == .idle ? "复制译图" : state.copyImageFeedback.title
                    toolbarPill(
                        title: copyImgTitle,
                        systemImage: state.copyImageFeedback == .copied ? "checkmark" : "doc.on.doc",
                        isPrimary: true,
                        isActive: false,
                        isDestructive: state.copyImageFeedback == .failed,
                        hint: "复制原图替换翻译结果到剪贴板 (⌘C / Enter)",
                        action: onCopyImage
                    )
                }

                toolbarIcon(
                    systemImage: "xmark",
                    label: "关闭",
                    hint: "关闭译图浮窗 (Esc)",
                    action: onDismiss
                )
            }
            .fixedSize(horizontal: true, vertical: true)

            if let hint = state.normalizedStatusHint {
                Text(hint)
                    .font(GTType.caption)
                    .foregroundStyle(GTColor.secondaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: state.toolbarMaxHintWidth)
                    .padding(.horizontal, GTSpacing.xxSmall)
                    .accessibilityLabel(hint)
            }
        }
        .padding(.horizontal, GTSpacing.xSmall)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var saveControl: some View {
        if state.isSavingImage {
            ScreenshotTranslatedToolbarButton(
                label: "正在保存译图",
                hint: "正在写入图片文件，请稍候",
                isDisabled: true,
                action: {}
            ) { _ in
                HStack(spacing: GTSpacing.xxSmall) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("保存中…")
                        .font(GTType.secondary.weight(.semibold))
                }
                .foregroundStyle(GTColor.secondaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(minHeight: 28)
                .background(
                    RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                        .fill(reduceTransparency ? GTColor.sectionFill : GTColor.cardSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                        .strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth)
                )
            }
        } else if state.saveFeedback != .idle {
            let isFailed = state.saveFeedback == .failed
            toolbarPill(
                title: state.saveFeedback.title,
                systemImage: isFailed ? "exclamationmark.triangle" : "checkmark",
                isPrimary: false,
                isActive: false,
                isDestructive: isFailed,
                hint: isFailed
                    ? "保存译图失败，可再次点击重试或使用 ⇧⌘S 另存为"
                    : "译图已保存到文件夹 (⌘S 再次保存，⇧⌘S 另存为)",
                action: onSaveImage
            )
        } else {
            toolbarIcon(
                systemImage: "square.and.arrow.down",
                label: "保存译图",
                hint: "保存译图到文件夹 (⌘S，⇧⌘S 另存为)",
                action: onSaveImage
            )
        }
    }

    private func toolbarIcon(
        systemImage: String,
        label: String,
        hint: String,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let baseFill = reduceTransparency ? GTColor.sectionFill : GTColor.cardSurface
        return ScreenshotTranslatedToolbarButton(
            label: label,
            hint: hint,
            isDisabled: isDisabled,
            action: action
        ) { isHovered in
            Image(systemName: systemImage)
                .font(GTType.secondary.weight(.medium))
                .foregroundStyle(isDisabled ? GTColor.secondaryText : GTColor.primaryText)
                .accessibilityHidden(true)
                .padding(4)
                .frame(minWidth: 28, minHeight: 28)
                .background(
                    RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                        .fill(baseFill)
                        .overlay {
                            if isHovered {
                                RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                                    .fill(GTColor.hoverFill)
                            }
                        }
                )
                .overlay(
                    RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                        .strokeBorder(GTColor.hairline, lineWidth: GTControlMetrics.fieldStrokeWidth)
                )
        }
    }

    private func toolbarPill(
        title: String,
        systemImage: String,
        isPrimary: Bool,
        isActive: Bool,
        isDestructive: Bool = false,
        isDisabled: Bool = false,
        hint: String,
        action: @escaping () -> Void
    ) -> some View {
        let emphasized = (isPrimary || isActive) && !isDestructive
        let baseFill: Color = emphasized
            ? GTColor.accent
            : (reduceTransparency ? GTColor.sectionFill : GTColor.cardSurface)
        let foreground: Color = isDisabled
            ? GTColor.secondaryText
            : (isDestructive ? GTColor.destructive : (emphasized ? GTColor.selectedSegmentText : GTColor.primaryText))
        let borderColor: Color = isDestructive
            ? GTColor.destructive.opacity(0.6)
            : (emphasized ? Color.clear : GTColor.hairline)

        return ScreenshotTranslatedToolbarButton(
            label: title,
            hint: hint,
            isDisabled: isDisabled,
            action: action
        ) { isHovered in
            HStack(spacing: GTSpacing.xxSmall) {
                Image(systemName: systemImage)
                    .font(GTType.caption.weight(.semibold))
                    .accessibilityHidden(true)
                Text(title)
                    .font(GTType.secondary.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(minHeight: 28)
            .background(
                RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                    .fill(baseFill)
                    .overlay {
                        if isHovered {
                            RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                                .fill(emphasized ? Color.white.opacity(0.14) : GTColor.hoverFill)
                        }
                    }
            )
            .overlay(
                RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: GTControlMetrics.fieldStrokeWidth)
            )
        }
    }
}

private struct ScreenshotTranslatedImageView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let state: ScreenshotTranslatedImageState
    let onToggleCompare: () -> Void
    let onCopyImage: () -> Void
    let onSaveImage: () -> Void
    let onCopyText: () -> Void
    let onRevealSavedImage: (String) -> Void
    let onDismiss: () -> Void

    var body: some View {
        let badgeBackground = reduceTransparency ? Color.black : Color.black.opacity(0.72)
        VStack(alignment: .center, spacing: ScreenshotTranslatedPanelLayout.toolbarSpacing) {
            ZStack(alignment: .topLeading) {
                if let nsImage = state.displayedImage {
                    Image(nsImage: nsImage)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: state.imageDisplaySize.width, height: state.imageDisplaySize.height)
                } else {
                    (reduceTransparency ? Color.black : Color.black.opacity(0.6))
                        .frame(width: state.imageDisplaySize.width, height: state.imageDisplaySize.height)
                }

                if state.isLoading {
                    Color.black.opacity(reduceTransparency ? 0.56 : 0.32)
                        .frame(width: state.imageDisplaySize.width, height: state.imageDisplaySize.height)
                        .overlay {
                            HStack(spacing: GTSpacing.xSmall) {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(Color.white)
                                Text(state.statusText ?? "正在识别并替换文字…")
                                    .font(GTType.secondary.weight(.medium))
                                    .foregroundStyle(Color.white)
                            }
                            .padding(.horizontal, GTSpacing.small)
                            .padding(.vertical, 7)
                            .background(badgeBackground)
                            .clipShape(Capsule())
                        }
                } else if state.showOriginal {
                    Text("原图")
                        .font(GTType.caption.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, GTSpacing.xSmall)
                        .padding(.vertical, 3)
                        .background(badgeBackground)
                        .clipShape(Capsule())
                        .padding(GTSpacing.xSmall)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: GTRadius.row, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.28), radius: 12, x: 0, y: 6)

            ScreenshotTranslatedToolbarView(
                state: state,
                onToggleCompare: onToggleCompare,
                onCopyImage: onCopyImage,
                onSaveImage: onSaveImage,
                onCopyText: onCopyText,
                onRevealSavedImage: onRevealSavedImage,
                onDismiss: onDismiss
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

@MainActor
public final class ScreenshotTranslatedImagePanelController: ScreenshotTranslatedImagePresenting {
    public var onCopyImage: (() -> Void)?
    public var onSaveImage: (() -> Void)?
    public var onSaveImageAs: (() -> Void)?
    public var onCopyText: (() -> Void)?
    public var onRevealSavedImage: ((String) -> Void)?
    public var onDismiss: (() -> Void)?

    public var isVisible: Bool { panel?.isVisible == true }
    public private(set) var isModalSavePresented = false

    private let state = ScreenshotTranslatedImageState()
    private var panel: ScreenshotTranslatedImagePanel?
    private var hostingView: NSHostingView<ScreenshotTranslatedImageView>?
    private let visibleFramesProvider: () -> [CGRect]
    private let feedbackDelay: Duration
    private var lastScreenFrame: CGRect?
    private var lastMeasuredToolbarFittingSize: CGSize?
    private var copyImageFeedbackTask: Task<Void, Never>?
    private var copyTextFeedbackTask: Task<Void, Never>?
    private var saveFeedbackTask: Task<Void, Never>?

    public init(
        visibleFramesProvider: @escaping () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) },
        feedbackDelay: Duration = .milliseconds(SelectionTranslateSupport.copyFeedbackMilliseconds)
    ) {
        self.visibleFramesProvider = visibleFramesProvider
        self.feedbackDelay = feedbackDelay
    }

    public func showLoading(originalImage: CGImage, screenFrame: CGRect, statusText: String) {
        copyImageFeedbackTask?.cancel()
        copyTextFeedbackTask?.cancel()
        saveFeedbackTask?.cancel()
        state.originalImage = NSImage(cgImage: originalImage, size: screenFrame.size)
        state.translatedImage = nil
        state.isLoading = true
        state.showOriginal = false
        state.statusText = statusText
        state.statusHint = nil
        state.savedImagePath = nil
        state.copyImageFeedback = .idle
        state.copyTextFeedback = .idle
        state.isSavingImage = false
        state.saveFeedback = .idle
        state.hasText = false
        panel?.isLoading = true
        present(at: screenFrame)
    }

    public func showTranslated(
        originalImage: CGImage,
        translatedImage: CGImage,
        originalText _: String,
        translatedText: String,
        screenFrame: CGRect,
        savedImagePath: String?,
        statusHint: String?
    ) {
        saveFeedbackTask?.cancel()
        state.originalImage = NSImage(cgImage: originalImage, size: screenFrame.size)
        state.translatedImage = NSImage(cgImage: translatedImage, size: screenFrame.size)
        state.isLoading = false
        state.showOriginal = false
        state.statusText = nil
        state.statusHint = statusHint
        state.savedImagePath = savedImagePath
        state.isSavingImage = false
        state.saveFeedback = .idle
        state.hasText = !translatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        panel?.isLoading = false
        present(at: screenFrame)
    }

    public func updateSavedImagePath(_ path: String?) {
        state.savedImagePath = path
        relayoutPanelIfVisible()
    }

    public func updateCopyFeedback(_ feedback: SelectionCopyFeedback, target: ScreenshotTranslatedCopyTarget) {
        let delay = feedbackDelay
        switch target {
        case .image:
            copyImageFeedbackTask?.cancel()
            state.copyImageFeedback = feedback
            relayoutPanelIfVisible()
            guard feedback != .idle else { return }
            copyImageFeedbackTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled else { return }
                self.state.copyImageFeedback = .idle
                self.relayoutPanelIfVisible()
            }
        case .text:
            copyTextFeedbackTask?.cancel()
            state.copyTextFeedback = feedback
            relayoutPanelIfVisible()
            guard feedback != .idle else { return }
            copyTextFeedbackTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled else { return }
                self.state.copyTextFeedback = .idle
                self.relayoutPanelIfVisible()
            }
        }
    }

    public func updateSaveState(isSaving: Bool, feedback: ScreenshotTranslatedSaveFeedback) {
        saveFeedbackTask?.cancel()
        state.isSavingImage = isSaving
        state.saveFeedback = feedback
        relayoutPanelIfVisible()
        guard !isSaving, feedback != .idle else { return }
        let delay = feedbackDelay
        saveFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.state.saveFeedback = .idle
            self.relayoutPanelIfVisible()
        }
    }

    public func setModalSavePresented(_ presented: Bool) {
        guard isModalSavePresented != presented else { return }
        isModalSavePresented = presented
        panel?.isModalSavePresented = presented
        if !presented, let panel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    public func dismiss() {
        copyImageFeedbackTask?.cancel()
        copyTextFeedbackTask?.cancel()
        saveFeedbackTask?.cancel()
        isModalSavePresented = false
        lastScreenFrame = nil
        lastMeasuredToolbarFittingSize = nil
        state.isLoading = false
        state.copyImageFeedback = .idle
        state.copyTextFeedback = .idle
        state.isSavingImage = false
        state.saveFeedback = .idle
        state.originalImage = nil
        state.translatedImage = nil
        panel?.orderOut(nil)
        panel?.stopMonitors()
        panel?.isLoading = false
        panel?.isModalSavePresented = false
    }

    public func containsInteraction(at location: CGPoint) -> Bool {
        guard let panel, panel.isVisible else { return false }
        if isModalSavePresented { return true }
        return panel.containsOwnedUI(at: location)
    }

    // MARK: - Test Seams

    var panelForTesting: ScreenshotTranslatedImagePanel? { panel }
    var stateForTesting: ScreenshotTranslatedImageState { state }
    var panelFrameForTesting: CGRect? { panel?.frame }
    var measuredToolbarFittingSizeForTesting: CGSize? { lastMeasuredToolbarFittingSize }
    var activeMonitorCountForTesting: Int { panel?.activeMonitorCount ?? 0 }

    func measureToolbarSize(maxWidth: CGFloat) -> CGSize {
        let view = ScreenshotTranslatedToolbarView(
            state: state,
            onToggleCompare: {},
            onCopyImage: {},
            onSaveImage: {},
            onCopyText: {},
            onRevealSavedImage: { _ in },
            onDismiss: {}
        )
        let measureHost = NSHostingView(rootView: view)
        measureHost.layoutSubtreeIfNeeded()
        let fit = measureHost.fittingSize
        lastMeasuredToolbarFittingSize = fit
        let measuredWidth = min(maxWidth, max(1, ceil(fit.width) + 4))
        let measuredHeight = max(
            ScreenshotTranslatedPanelLayout.toolbarReservedHeight,
            ceil(fit.height) + 4
        )
        return CGSize(width: measuredWidth, height: measuredHeight)
    }

    private func relayoutPanelIfVisible() {
        guard let panel, panel.isVisible, let screenFrame = lastScreenFrame else { return }
        guard let layout = computeLayout(for: screenFrame) else { return }
        state.imageDisplaySize = layout.imageDisplaySize
        if panel.frame != layout.panelFrame {
            panel.setFrame(layout.panelFrame, display: true)
        }
    }

    private func computeLayout(for screenFrame: CGRect) -> (panelFrame: CGRect, imageDisplaySize: CGSize)? {
        let visibleFrames = visibleFramesProvider()
        let center = CGPoint(x: screenFrame.midX, y: screenFrame.midY)
        guard let visibleFrame = OverlayLayout.owningVisibleFrame(for: center, in: visibleFrames)
            ?? visibleFrames.first else {
            return nil
        }
        let safeWidth = max(120, visibleFrame.insetBy(dx: 12, dy: 12).width)
        state.toolbarMaxHintWidth = min(safeWidth, max(460, screenFrame.width))
        let toolbarSize = measureToolbarSize(maxWidth: safeWidth)
        return ScreenshotTranslatedPanelLayout.panelFrame(
            forScreenFrame: screenFrame,
            visibleFrame: visibleFrame,
            toolbarSize: toolbarSize
        )
    }

    private func present(at screenFrame: CGRect) {
        lastScreenFrame = screenFrame
        guard let layout = computeLayout(for: screenFrame) else {
            dismiss()
            return
        }
        state.imageDisplaySize = layout.imageDisplaySize

        let host: NSHostingView<ScreenshotTranslatedImageView>
        if let existing = hostingView {
            host = existing
        } else {
            let root = ScreenshotTranslatedImageView(
                state: state,
                onToggleCompare: { [weak self] in
                    guard let self, !self.state.isLoading, !self.isModalSavePresented else { return }
                    self.state.showOriginal.toggle()
                    self.relayoutPanelIfVisible()
                },
                onCopyImage: { [weak self] in
                    guard let self, !self.state.isLoading, !self.isModalSavePresented else { return }
                    self.onCopyImage?()
                },
                onSaveImage: { [weak self] in
                    guard let self, !self.state.isLoading, !self.state.isSavingImage, !self.isModalSavePresented else { return }
                    self.onSaveImage?()
                },
                onCopyText: { [weak self] in
                    guard let self, !self.state.isLoading, !self.isModalSavePresented else { return }
                    self.onCopyText?()
                },
                onRevealSavedImage: { [weak self] path in
                    guard let self, !self.isModalSavePresented else { return }
                    self.onRevealSavedImage?(path)
                    self.onDismiss?()
                    self.dismiss()
                },
                onDismiss: { [weak self] in
                    self?.onDismiss?()
                    self?.dismiss()
                }
            )
            let created = NSHostingView(rootView: root)
            hostingView = created
            host = created
        }

        if let panel {
            panel.isLoading = state.isLoading
            panel.isModalSavePresented = isModalSavePresented
            if panel.contentView !== host {
                panel.contentView = host
            }
            panel.setFrame(layout.panelFrame, display: true)
            if !panel.isVisible {
                if !isModalSavePresented {
                    panel.startMonitors()
                }
                panel.makeKeyAndOrderFront(nil)
            }
        } else {
            let createdPanel = ScreenshotTranslatedImagePanel(contentRect: layout.panelFrame)
            createdPanel.isLoading = state.isLoading
            createdPanel.isModalSavePresented = isModalSavePresented
            createdPanel.onEscape = { [weak self] in
                guard let self, !self.isModalSavePresented else { return }
                self.onDismiss?()
                self.dismiss()
            }
            createdPanel.onOutsideClick = { [weak self] in
                guard let self, !self.isModalSavePresented else { return }
                self.onDismiss?()
                self.dismiss()
            }
            createdPanel.onToggleCompare = { [weak self] in
                guard let self, !self.state.isLoading, !self.isModalSavePresented else { return }
                self.state.showOriginal.toggle()
                self.relayoutPanelIfVisible()
            }
            createdPanel.onCopyImage = { [weak self] in
                guard let self, !self.state.isLoading, !self.isModalSavePresented else { return }
                self.onCopyImage?()
            }
            createdPanel.onSaveImage = { [weak self] in
                guard let self, !self.state.isLoading, !self.state.isSavingImage, !self.isModalSavePresented else { return }
                self.onSaveImage?()
            }
            createdPanel.onSaveImageAs = { [weak self] in
                guard let self, !self.state.isLoading, !self.state.isSavingImage, !self.isModalSavePresented else { return }
                self.onSaveImageAs?()
            }
            createdPanel.contentView = host
            self.panel = createdPanel
            if !isModalSavePresented {
                createdPanel.startMonitors()
            }
            createdPanel.makeKeyAndOrderFront(nil)
        }
    }
}
