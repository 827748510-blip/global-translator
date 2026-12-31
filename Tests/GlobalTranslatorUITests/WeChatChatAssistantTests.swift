import AppKit
import SwiftUI
import Testing
@testable import GlobalTranslatorCapture
@testable import GlobalTranslatorCore
@testable import GlobalTranslatorUI

@MainActor
private final class SpyWeChatActions: WeChatChatAssistantActions {
    var analyzeCalls = 0
    var moved: [(UUID, Int)] = []
    var removed: [UUID] = []
    var cleared = false
    var copied: [(UUID, String)] = []

    func chooseScreenshotFiles() {}
    func pasteScreenshotsFromClipboard() {}
    func captureScreenRegionForChat() {}
    func importDroppedFileURLs(_: [URL]) {}
    func removeScreenshot(id: UUID) { removed.append(id) }
    func moveScreenshot(id: UUID, direction: Int) { moved.append((id, direction)) }
    func clearAll() { cleared = true }
    func analyze(editedTranscript _: String?, userNote _: String, redactSensitiveInfo _: Bool) {
        analyzeCalls += 1
    }
    func copyReplySuggestion(id: UUID, text: String) { copied.append((id, text)) }
    func openSettings() {}
    func closeAssistant() {}
}

@MainActor
private final class MinimalSettingsActions: SettingsActions {
    func setAutomaticTranslation(_: Bool) {}
    func setSelectionTranslate(_: Bool) {}
    func setVideoTranslate(_: Bool) {}
    func setPromptOptimizeMode(_: PromptOptimizeMode) {}
    func setAutoCopyScreenshotTranslation(_: Bool) {}
    func setSaveScreenshotImage(_: Bool) {}
    func setCopyScreenshotImage(_: Bool) {}
    func chooseScreenshotSaveDirectory() {}
    func openScreenshotSaveDirectory() {}
    func resetScreenshotSaveDirectory() {}
    func setScreenshotTranslateHotkey(_: KeyboardShortcutSpec) {}
    func beginScreenshotHotkeyRecording() {}
    func cancelScreenshotHotkeyRecording() {}
    func selectBackend(_: BackendKind) {}
    func saveAPIKey(_: String) async throws {}
    func deleteAPIKey() async throws {}
    func testConnection() async throws -> BackendHealth { BackendHealth(status: .healthy, message: "ok") }
    func setLocalConfiguration(baseURL _: String, model _: String) {}
    func setDeepSeekModel(_: String) {}
    func requestPermission(_: PermissionKind) {}
    func refreshPermissions() {}
    func openSystemSettings(_: PermissionKind) {}
    func addCurrentAppTranslation() {}
    func chooseTranslatedApplications() {}
    func removeTranslationApplication(bundleIdentifier _: String) {}
    func clearCache() async throws {}
    func openLogs() {}
    func openGitHubRepository() {}
    func dismissGitHubStarPrompt() {}
    func quit() {}
}

@MainActor
@Suite(.serialized)
struct WeChatChatAssistantTests {
    @Test
    func viewModelTracksDraftsPrivacyBoundaryAndActions() {
        let spy = SpyWeChatActions()
        let vm = WeChatChatAssistantViewModel(actions: spy)
        #expect(!vm.canAnalyze)
        #expect(vm.redactSensitiveInfo)
        #expect(vm.privacyBoundaryDescription == WeChatChatAnalysisSupport.cloudPrivacyBoundaryCopy)

        vm.backendKind = .local
        #expect(vm.privacyBoundaryDescription == WeChatChatAnalysisSupport.localPrivacyBoundaryCopy)

        let draft = WeChatScreenshotDraft(displayName: "chat1.png")
        vm.screenshots = [draft]
        #expect(vm.canAnalyze)

        vm.moveScreenshot(id: draft.id, direction: 1)
        #expect(spy.moved.count == 1)

        vm.triggerAnalyze()
        #expect(spy.analyzeCalls == 1)

        let suggestion = ChatReplySuggestion(
            strategy: "温和共情",
            tone: "温和",
            replyText: "好的，我理解你的想法，我们明天细聊。",
            rationale: "缓和节奏"
        )
        vm.copyReplySuggestion(suggestion)
        vm.markReplyCopied(id: suggestion.id)
        #expect(spy.copied.count == 1)
        #expect(vm.copiedSuggestionID == suggestion.id)

        vm.clearAll()
        #expect(spy.cleared)
        #expect(vm.copiedSuggestionID == nil)
    }

    @Test
    func screenshotToolbarIncludesAnalyzeIntentActionAndSettingsRendersCleanly() throws {
        var didTriggerAnalyzeIntent = false
        let toolbar = ScreenshotAnnotationToolbarView(
            state: ScreenshotAnnotationToolbarState(),
            onSelectTool: { _ in },
            onUndo: {},
            onClear: {},
            onCancel: {},
            onSave: {},
            onCopy: {},
            onExtractText: {},
            onAnalyzeIntent: { didTriggerAnalyzeIntent = true },
            onTranslate: {}
        )
        let toolbarImage = try renderView(toolbar, appearance: .aqua)
        #expect(toolbarImage.size.width > 200)
        #expect(toolbarImage.size.height >= 36)
        toolbar.onAnalyzeIntent()
        #expect(didTriggerAnalyzeIntent)

        let vm = SettingsViewModel(actions: MinimalSettingsActions())
        let settingsView = SettingsPopoverView(viewModel: vm, maxHeight: 760)
            .modifier(GTSettingsPanelChrome(cornerRadius: GTRadius.card))
        let settingsImage = try renderView(settingsView, appearance: .aqua)
        #expect(settingsImage.size.width == GTPopoverMetrics.width)
        #expect(settingsImage.size.height > 0)
    }

    @Test
    func assistantViewRendersLightAndDarkAcrossStates() throws {
        let spy = SpyWeChatActions()
        let vm = WeChatChatAssistantViewModel(actions: spy)
        vm.screenshots = [
            WeChatScreenshotDraft(displayName: "chat_01.png", status: .ready(messageCount: 4)),
            WeChatScreenshotDraft(displayName: "chat_02.png", status: .lowQuality(messageCount: 2))
        ]
        vm.phase = .completed(ChatIntentAnalysisResult(
            conversationKind: .group,
            addressedStatus: .likelyToOthers,
            addressedExplanation: "丙同事在引用并回复乙同事关于请假的发言，没有 @ 你或你的消息。",
            confidence: .medium,
            intentSummary: "丙同事在回应乙同事，表示可以先考虑，等休假回来再商量。",
            keySignals: ["引用乙同事的发言", "无 @ 你或右侧消息"],
            uncertainties: ["尚不明确是否涉及外部联调"],
            replySuggestions: [
                ChatReplySuggestion(
                    strategy: "顺手附和",
                    tone: "轻松",
                    replyText: "好呀，等回来再一起对细节～",
                    rationale: "通常无需插话；若想参与可轻松附和。"
                )
            ],
            notices: [
                ChatQualityNotice(
                    kind: .groupChatDetected,
                    severity: .info,
                    message: WeChatChatAnalysisSupport.groupChatDetectedNoticeCopy
                ),
                ChatQualityNotice(
                    kind: .sensitiveContentRedacted,
                    severity: .info,
                    message: WeChatChatAnalysisSupport.sensitiveContentRedactedCopy(count: 1, categories: [.phoneNumber])
                )
            ]
        ))

        vm.isControlsExpanded = false
        vm.isDetailsExpanded = true
        for scheme in [ColorScheme.light, .dark] {
            let rendered = try renderView(
                WeChatChatAssistantView(viewModel: vm).colorScheme(scheme),
                appearance: scheme == .dark ? .darkAqua : .aqua
            )
            #expect(rendered.size.width >= 560)
            #expect(rendered.size.height >= 580)
        }

        vm.isControlsExpanded = true
        let expandedRendered = try renderView(WeChatChatAssistantView(viewModel: vm), appearance: .aqua)
        #expect(expandedRendered.size.width >= 560)
        #expect(expandedRendered.size.height >= 580)

        vm.phase = .failed(
            message: WeChatChatAnalysisSupport.ocrFailedCopy,
            recoveryHint: "请重新上传更清晰的截图",
            showsOpenSettings: false
        )
        let failedImage = try renderView(WeChatChatAssistantView(viewModel: vm), appearance: .aqua)
        #expect(failedImage.size.width >= 560)
    }

    @Test
    func windowControllerConfiguresFloatingNonHidingPanelAndPresents() throws {
        let controller = WeChatChatAssistantWindowController()
        let vm = WeChatChatAssistantViewModel(actions: SpyWeChatActions())
        controller.present(viewModel: vm)
        defer { controller.dismiss() }

        #expect(controller.isVisible)
        let panel = try #require(controller.panelForTesting)
        #expect(!panel.hidesOnDeactivate)
        #expect(panel.level == .floating)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.canBecomeKey)
        #expect(panel.frame.width >= 560)
        #expect(panel.frame.height >= 580)
    }

    private func renderView<V: View>(_ view: V, appearance: NSAppearance.Name) throws -> NSImage {
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: appearance)
        let size = hosting.fittingSize
        let resolvedSize = NSSize(width: max(360, size.width), height: max(480, size.height))
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: resolvedSize),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: appearance)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = hosting
        hosting.frame = CGRect(origin: .zero, size: resolvedSize)
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            throw NSError(domain: "WeChatChatAssistantTests", code: 1)
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let image = NSImage(size: hosting.bounds.size)
        image.addRepresentation(rep)
        return image
    }
}
