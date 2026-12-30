import AppKit
import Foundation
import GlobalTranslatorCore
import Observation

public enum WeChatScreenshotDraftStatus: Equatable, Sendable {
    case pending
    case recognizing
    case ready(messageCount: Int)
    case lowQuality(messageCount: Int)
    case failed(reason: String)

    public var badgeText: String {
        switch self {
        case .pending:
            return "待识别"
        case .recognizing:
            return "识别中…"
        case .ready(let count):
            return "已识别 \(count) 条"
        case .lowQuality(let count):
            return "较模糊 · \(count) 条"
        case .failed:
            return "未识别成功"
        }
    }
}

public struct WeChatScreenshotDraft: Identifiable, Equatable {
    public let id: UUID
    public let displayName: String
    public let thumbnail: NSImage?
    public var status: WeChatScreenshotDraftStatus

    public init(
        id: UUID = UUID(),
        displayName: String,
        thumbnail: NSImage? = nil,
        status: WeChatScreenshotDraftStatus = .pending
    ) {
        self.id = id
        self.displayName = displayName
        self.thumbnail = thumbnail
        self.status = status
    }

    public static func == (lhs: WeChatScreenshotDraft, rhs: WeChatScreenshotDraft) -> Bool {
        lhs.id == rhs.id
            && lhs.displayName == rhs.displayName
            && lhs.status == rhs.status
    }
}

public enum WeChatChatAssistantPhase: Equatable {
    case idle
    case extractingOCR
    case analyzing
    case completed(ChatIntentAnalysisResult)
    case failed(message: String, recoveryHint: String?, showsOpenSettings: Bool)
}

@MainActor
public protocol WeChatChatAssistantActions: AnyObject {
    func chooseScreenshotFiles()
    func pasteScreenshotsFromClipboard()
    func captureScreenRegionForChat()
    func importDroppedFileURLs(_ urls: [URL])
    func removeScreenshot(id: UUID)
    func moveScreenshot(id: UUID, direction: Int)
    func clearAll()
    func analyze(editedTranscript: String?, userNote: String, redactSensitiveInfo: Bool)
    func copyReplySuggestion(id: UUID, text: String)
    func openSettings()
    func closeAssistant()
}

@MainActor
@Observable
public final class WeChatChatAssistantViewModel {
    public var screenshots: [WeChatScreenshotDraft] = []
    public var extractedContext: ChatConversationContext?
    public var editableTranscript: String = "" {
        didSet {
            guard oldValue != editableTranscript else { return }
            if !isApplyingExtractedTranscript {
                hasManualTranscriptEdit = true
            }
        }
    }
    public var isTranscriptExpanded: Bool = false
    public var isControlsExpanded: Bool = true
    public var isDetailsExpanded: Bool = false
    public var userNote: String = ""
    public var redactSensitiveInfo: Bool = true
    public var backendKind: BackendKind = .deepSeekCloud
    public var phase: WeChatChatAssistantPhase = .idle
    public var copiedSuggestionID: UUID?
    public var transientFeedback: String?
    public var isOCRDirty: Bool = false

    @ObservationIgnored
    public var hasManualTranscriptEdit: Bool = false
    @ObservationIgnored
    private var isApplyingExtractedTranscript: Bool = false
    @ObservationIgnored
    private weak var actions: (any WeChatChatAssistantActions)?
    @ObservationIgnored
    private var copyFeedbackTask: Task<Void, Never>?
    @ObservationIgnored
    private var copyFeedbackGeneration: UInt64 = 0
    @ObservationIgnored
    private var transientFeedbackTask: Task<Void, Never>?
    @ObservationIgnored
    private var transientFeedbackGeneration: UInt64 = 0

    public init(actions: (any WeChatChatAssistantActions)? = nil) {
        self.actions = actions
    }

    public func bind(actions: any WeChatChatAssistantActions) {
        self.actions = actions
    }

    public var isBusy: Bool {
        switch phase {
        case .extractingOCR, .analyzing:
            return true
        case .idle, .completed, .failed:
            return false
        }
    }

    public var canAnalyze: Bool {
        guard !isBusy else { return false }
        if !screenshots.isEmpty { return true }
        return !editableTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var canAddMoreScreenshots: Bool {
        screenshots.count < WeChatChatAnalysisSupport.maxScreenshots
    }

    public var privacyBoundaryDescription: String {
        switch backendKind {
        case .local:
            return WeChatChatAnalysisSupport.localPrivacyBoundaryCopy
        case .deepSeekCloud:
            return WeChatChatAnalysisSupport.cloudPrivacyBoundaryCopy
        }
    }

    public var analyzeButtonTitle: String {
        switch phase {
        case .extractingOCR:
            return "正在本机识别截图文字…"
        case .analyzing:
            return "正在分析上下文并生成回复…"
        case .completed:
            return "重新分析"
        case .idle, .failed:
            return "分析对方意图并生成回复"
        }
    }

    public func applyExtractedTranscript(_ transcript: String, force: Bool = false) {
        guard force || !hasManualTranscriptEdit || editableTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        isApplyingExtractedTranscript = true
        editableTranscript = transcript
        isApplyingExtractedTranscript = false
        hasManualTranscriptEdit = false
    }

    public func resetTranscriptAndContext() {
        extractedContext = nil
        isApplyingExtractedTranscript = true
        editableTranscript = ""
        isApplyingExtractedTranscript = false
        hasManualTranscriptEdit = false
        isOCRDirty = false
        isControlsExpanded = true
        isDetailsExpanded = false
    }

    public func chooseScreenshotFiles() {
        actions?.chooseScreenshotFiles()
    }

    public func pasteScreenshotsFromClipboard() {
        actions?.pasteScreenshotsFromClipboard()
    }

    public func captureScreenRegionForChat() {
        actions?.captureScreenRegionForChat()
    }

    public func importDroppedFileURLs(_ urls: [URL]) {
        actions?.importDroppedFileURLs(urls)
    }

    public func removeScreenshot(id: UUID) {
        actions?.removeScreenshot(id: id)
    }

    public func moveScreenshot(id: UUID, direction: Int) {
        actions?.moveScreenshot(id: id, direction: direction)
    }

    public func clearAll() {
        copyFeedbackTask?.cancel()
        copiedSuggestionID = nil
        isControlsExpanded = true
        isDetailsExpanded = false
        actions?.clearAll()
    }

    public func triggerAnalyze() {
        guard canAnalyze else { return }
        let edited = hasManualTranscriptEdit || screenshots.isEmpty ? editableTranscript : nil
        actions?.analyze(
            editedTranscript: edited,
            userNote: userNote,
            redactSensitiveInfo: redactSensitiveInfo
        )
    }

    public func copyReplySuggestion(_ suggestion: ChatReplySuggestion) {
        actions?.copyReplySuggestion(id: suggestion.id, text: suggestion.replyText)
    }

    public func markReplyCopied(id: UUID) {
        copyFeedbackGeneration &+= 1
        let generation = copyFeedbackGeneration
        copiedSuggestionID = id
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.copyFeedbackGeneration == generation else { return }
            self.copiedSuggestionID = nil
        }
    }

    public func showTransientFeedback(_ message: String, duration: Duration = .seconds(3)) {
        transientFeedbackGeneration &+= 1
        let generation = transientFeedbackGeneration
        transientFeedbackTask?.cancel()
        transientFeedback = message
        transientFeedbackTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.transientFeedbackGeneration == generation else { return }
            self.transientFeedback = nil
        }
    }

    public func openSettings() {
        actions?.openSettings()
    }

    public func closeAssistant() {
        actions?.closeAssistant()
    }
}
