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
    private var panel: WeChatChatAssistantPanel?
    private var hostingController: NSHostingController<WeChatChatAssistantView>?
    public var onClose: (() -> Void)?

    public var isVisible: Bool {
        panel?.isVisible == true
    }

    public override init() {
        super.init()
    }

    public func present(viewModel: WeChatChatAssistantViewModel) {
        if let existing = panel, let hosting = hostingController {
            hosting.rootView = WeChatChatAssistantView(viewModel: viewModel)
            existing.onPasteShortcut = { [weak viewModel] in
                viewModel?.pasteScreenshotsFromClipboard()
            }
            NSApplication.shared.activate()
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let initialRect = NSRect(x: 0, y: 0, width: 620, height: 740)
        let newPanel = WeChatChatAssistantPanel(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        newPanel.title = "微信聊天意图与回复助手"
        newPanel.isReleasedWhenClosed = false
        newPanel.minSize = NSSize(width: 520, height: 560)
        newPanel.delegate = self
        newPanel.onPasteShortcut = { [weak viewModel] in
            viewModel?.pasteScreenshotsFromClipboard()
        }

        let hosting = NSHostingController(rootView: WeChatChatAssistantView(viewModel: viewModel))
        newPanel.contentViewController = hosting
        newPanel.center()

        panel = newPanel
        hostingController = hosting
        NSApplication.shared.activate()
        newPanel.makeKeyAndOrderFront(nil)
    }

    public func dismiss() {
        panel?.orderOut(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}
