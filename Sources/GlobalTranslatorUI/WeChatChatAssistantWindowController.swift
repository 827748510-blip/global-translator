import AppKit
import SwiftUI

@MainActor
public protocol WeChatChatAssistantPresenting: AnyObject {
    var isVisible: Bool { get }
    var onClose: (() -> Void)? { get set }
    func present(viewModel: WeChatChatAssistantViewModel)
    func dismiss()
}

@MainActor
public final class NullWeChatChatPresenter: WeChatChatAssistantPresenting {
    public var isVisible: Bool = false
    public var onClose: (() -> Void)?

    public init() {}

    public func present(viewModel _: WeChatChatAssistantViewModel) {
        isVisible = true
    }

    public func dismiss() {
        isVisible = false
    }
}

final class WeChatChatAssistantPanel: NSPanel {
    var onPasteShortcut: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            // Let text fields and editors handle normal text paste.
            if firstResponder is NSTextView || firstResponder is NSTextField {
                return super.performKeyEquivalent(with: event)
            }
            onPasteShortcut?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
public final class WeChatChatAssistantWindowController: NSObject, WeChatChatAssistantPresenting, NSWindowDelegate {
    private static let defaultSize = CGSize(width: 620, height: 740)
    private static let minimumSize = NSSize(width: 520, height: 560)
    private static let screenMargin: CGFloat = 24

    private var panel: WeChatChatAssistantPanel?
    private var hostingController: NSHostingController<WeChatChatAssistantView>?
    private weak var currentViewModel: WeChatChatAssistantViewModel?
    public var onClose: (() -> Void)?

    public var isVisible: Bool {
        panel?.isVisible == true
    }

    var panelForTesting: NSPanel? { panel }

    public override init() {
        super.init()
    }

    public static func centeredFrame(size: CGSize, on visibleFrame: CGRect) -> CGRect {
        let safeFrame = visibleFrame.insetBy(dx: screenMargin, dy: screenMargin)
        let width = min(size.width, max(1, safeFrame.width))
        let height = min(size.height, max(1, safeFrame.height))
        let x = safeFrame.midX - width * 0.5
        let y = safeFrame.midY - height * 0.5
        return CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }

    public func present(viewModel: WeChatChatAssistantViewModel) {
        let activeScreen = Self.activeScreen()
        let visibleFrame = activeScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        if let existing = panel, let hosting = hostingController {
            if currentViewModel !== viewModel {
                hosting.rootView = WeChatChatAssistantView(viewModel: viewModel)
                currentViewModel = viewModel
            }
            existing.onPasteShortcut = { [weak viewModel] in
                viewModel?.pasteScreenshotsFromClipboard()
            }
            if !existing.isVisible {
                let targetSize = CGSize(
                    width: max(existing.minSize.width, existing.frame.width),
                    height: max(existing.minSize.height, existing.frame.height)
                )
                existing.setFrame(Self.centeredFrame(size: targetSize, on: visibleFrame), display: true)
            }
            existing.orderFrontRegardless()
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let targetFrame = Self.centeredFrame(size: Self.defaultSize, on: visibleFrame)
        let newPanel = WeChatChatAssistantPanel(
            contentRect: targetFrame,
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.title = "微信聊天意图与回复助手"
        newPanel.isReleasedWhenClosed = false
        newPanel.hidesOnDeactivate = false
        newPanel.isFloatingPanel = true
        newPanel.becomesKeyOnlyIfNeeded = false
        newPanel.level = .floating
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.minSize = Self.minimumSize
        newPanel.delegate = self
        newPanel.onPasteShortcut = { [weak viewModel] in
            viewModel?.pasteScreenshotsFromClipboard()
        }

        let hosting = NSHostingController(rootView: WeChatChatAssistantView(viewModel: viewModel))
        hosting.sizingOptions = []
        newPanel.contentViewController = hosting
        newPanel.setFrame(targetFrame, display: true)

        panel = newPanel
        hostingController = hosting
        currentViewModel = viewModel
        newPanel.orderFrontRegardless()
        newPanel.makeKeyAndOrderFront(nil)
    }

    public func dismiss() {
        panel?.orderOut(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    private static func activeScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }
}
