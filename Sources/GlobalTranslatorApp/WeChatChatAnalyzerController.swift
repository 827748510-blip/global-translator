import AppKit
import CoreGraphics
import Foundation
import GlobalTranslatorCapture
import GlobalTranslatorCore
import GlobalTranslatorUI
import ImageIO
import UniformTypeIdentifiers

@MainActor
public final class WeChatChatAnalyzerController: WeChatChatAssistantActions {
    private struct LoadedScreenshot {
        let id: UUID
        let displayName: String
        let image: CGImage
        let thumbnail: NSImage?
    }

    public let viewModel: WeChatChatAssistantViewModel

    private let presenter: any WeChatChatAssistantPresenting
    private let extractor: any WeChatScreenshotExtracting
    private let analyzer: () -> (any WeChatChatAnalyzing)?
    private let backendReadiness: () -> ScreenshotBackendReadiness
    private let regionSelector: any RegionSelectionPresenting
    private let regionCapturer: any RegionScreenCapturing
    private let permissions: any PermissionControlling
    private let logger: any AppRuntimeLogger
    private let filePickerPresenter: @MainActor () async -> [URL]
    private let clipboardImageReader: @MainActor () -> [CGImage]
    private let pasteboardWriter: (String) throws -> Void
    private let requestScreenCapture: () -> Void

    private var loadedScreenshots: [LoadedScreenshot] = []
    private var activeTask: Task<Void, Never>?
    private var taskGeneration: UInt64 = 0
    private var isStopped = false

    public var onOpenSettings: (() -> Void)?
    public var isVisible: Bool { presenter.isVisible }

    public init(
        presenter: any WeChatChatAssistantPresenting,
        extractor: any WeChatScreenshotExtracting = WeChatScreenshotContextExtractor(),
        analyzer: @escaping () -> (any WeChatChatAnalyzing)?,
        backendReadiness: @escaping () -> ScreenshotBackendReadiness,
        regionSelector: any RegionSelectionPresenting = NullRegionSelector(),
        regionCapturer: any RegionScreenCapturing = NullRegionCapturer(),
        permissions: any PermissionControlling,
        logger: any AppRuntimeLogger,
        filePickerPresenter: (@MainActor () async -> [URL])? = nil,
        clipboardImageReader: @escaping @MainActor () -> [CGImage] = {
            WeChatChatAnalyzerController.readImagesFromGeneralPasteboard()
        },
        pasteboardWriter: @escaping (String) throws -> Void = { text in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else {
                throw SelectionCopyError.writeFailed
            }
        },
        requestScreenCapture: @escaping () -> Void = {}
    ) {
        self.presenter = presenter
        self.extractor = extractor
        self.analyzer = analyzer
        self.backendReadiness = backendReadiness
        self.regionSelector = regionSelector
        self.regionCapturer = regionCapturer
        self.permissions = permissions
        self.logger = logger
        self.filePickerPresenter = filePickerPresenter ?? Self.defaultFilePicker
        self.clipboardImageReader = clipboardImageReader
        self.pasteboardWriter = pasteboardWriter
        self.requestScreenCapture = requestScreenCapture
        self.viewModel = WeChatChatAssistantViewModel()
        self.viewModel.bind(actions: self)
        self.presenter.onClose = { [weak self] in
            self?.cancelActiveWork()
        }
    }

    public func setBackend(_ kind: BackendKind) {
        viewModel.backendKind = kind
    }

    public func present() {
        guard !isStopped else { return }
        presenter.present(viewModel: viewModel)
    }

    public func presentAndAnalyzeCapturedScreenshot(_ image: CGImage) {
        guard !isStopped else { return }
        cancelActiveWork()
        if !presenter.isVisible {
            clearStateLocked()
        }
        guard loadedScreenshots.count < WeChatChatAnalysisSupport.maxScreenshots else {
            presenter.present(viewModel: viewModel)
            viewModel.showTransientFeedback(WeChatChatAnalysisSupport.tooManyScreenshotsCopy)
            return
        }
        let nextIndex = loadedScreenshots.count + 1
        appendImage(Self.downsample(image, maxDimension: 2_560), displayName: "框选截图 \(nextIndex)")
        markScreenshotsChanged()
        logger.event("wechat_chat_screenshots_imported", fields: [
            "source": "screenshot_toolbar",
            "added": "1",
            "total": String(loadedScreenshots.count)
        ])
        presenter.present(viewModel: viewModel)
        analyze(
            editedTranscript: nil,
            userNote: viewModel.userNote,
            redactSensitiveInfo: viewModel.redactSensitiveInfo
        )
    }

    public func dismiss() {
        cancelActiveWork()
        presenter.dismiss()
    }

    public func stop() {
        isStopped = true
        cancelActiveWork()
        clearStateLocked()
        presenter.dismiss()
        presenter.onClose = nil
    }

    // MARK: - WeChatChatAssistantActions

    public func chooseScreenshotFiles() {
        guard !isStopped, !viewModel.isBusy else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.isStopped else { return }
            let urls = await self.filePickerPresenter()
            guard !urls.isEmpty, !self.isStopped else { return }
            self.importDroppedFileURLs(urls)
        }
    }

    public func importDroppedFileURLs(_ urls: [URL]) {
        guard !isStopped, !viewModel.isBusy, !urls.isEmpty else { return }
        var addedCount = 0
        var invalidCount = 0
        var tooLargeCount = 0
        var overflowCount = 0

        for url in urls {
            guard loadedScreenshots.count < WeChatChatAnalysisSupport.maxScreenshots else {
                overflowCount += 1
                continue
            }
            do {
                let image = try Self.loadImage(from: url)
                let name = url.lastPathComponent.isEmpty ? "微信截图" : url.lastPathComponent
                appendImage(image, displayName: name)
                addedCount += 1
            } catch WeChatChatAnalysisError.imageTooLarge {
                tooLargeCount += 1
            } catch {
                invalidCount += 1
            }
        }

        if addedCount > 0 {
            markScreenshotsChanged()
            logger.event("wechat_chat_screenshots_imported", fields: [
                "source": "file",
                "added": String(addedCount),
                "total": String(loadedScreenshots.count)
            ])
        }
        reportImportFeedback(
            added: addedCount,
            invalid: invalidCount,
            tooLarge: tooLargeCount,
            overflow: overflowCount
        )
    }

    public func pasteScreenshotsFromClipboard() {
        guard !isStopped, !viewModel.isBusy else { return }
        let images = clipboardImageReader()
        guard !images.isEmpty else {
            viewModel.showTransientFeedback("剪贴板里没有检测到图片，请先截图或复制微信聊天图片。")
            return
        }
        var addedCount = 0
        var overflowCount = 0
        for image in images {
            guard loadedScreenshots.count < WeChatChatAnalysisSupport.maxScreenshots else {
                overflowCount += 1
                continue
            }
            let normalized = Self.downsample(image, maxDimension: 2_560)
            let index = loadedScreenshots.count + 1
            appendImage(normalized, displayName: "剪贴板截图 \(index)")
            addedCount += 1
        }
        if addedCount > 0 {
            markScreenshotsChanged()
            logger.event("wechat_chat_screenshots_imported", fields: [
                "source": "clipboard",
                "added": String(addedCount),
                "total": String(loadedScreenshots.count)
            ])
        }
        reportImportFeedback(added: addedCount, invalid: 0, tooLarge: 0, overflow: overflowCount)
    }

    public func captureScreenRegionForChat() {
        guard !isStopped, !viewModel.isBusy else { return }
        guard viewModel.canAddMoreScreenshots else {
            viewModel.showTransientFeedback(WeChatChatAnalysisSupport.tooManyScreenshotsCopy)
            return
        }
        let snapshot = permissions.snapshot
        if snapshot.secureInputEnabled || snapshot.sessionLocked {
            viewModel.phase = .failed(
                message: WeChatChatAnalysisSupport.protectedCaptureCopy,
                recoveryHint: "请先退出密码输入框或解锁屏幕后再尝试框选截屏。",
                showsOpenSettings: false
            )
            return
        }
        if !snapshot.screenCaptureAuthorized {
            requestScreenCapture()
            guard permissions.snapshot.screenCaptureAuthorized else {
                viewModel.phase = .failed(
                    message: WeChatChatAnalysisSupport.missingScreenCaptureCopy,
                    recoveryHint: "授权屏幕录制权限后即可框选截屏，也可先直接拖入本地截图。",
                    showsOpenSettings: true
                )
                return
            }
        }

        cancelActiveWork()
        taskGeneration &+= 1
        let generation = taskGeneration
        let wasVisible = presenter.isVisible
        if wasVisible {
            presenter.dismiss()
        }

        activeTask = Task { @MainActor [weak self] in
            defer {
                if let self, !self.isStopped, self.taskGeneration == generation, wasVisible {
                    self.presenter.present(viewModel: self.viewModel)
                }
            }
            guard let self else { return }
            let preCapturedWindows = ScreenshotWindowDetector.onScreenWindows(
                primaryDisplayFrame: NSScreen.screens.first?.frame
            )
            var frozenDisplays: [FrozenDisplaySnapshot]
            do {
                frozenDisplays = try await self.regionCapturer.captureFrozenDisplays()
            } catch is CancellationError {
                return
            } catch {
                frozenDisplays = []
            }
            guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else {
                frozenDisplays.removeAll(keepingCapacity: false)
                return
            }
            let outcome = await self.regionSelector.selectRegion(
                frozenDisplays: frozenDisplays,
                windowCandidates: preCapturedWindows
            )
            guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else {
                frozenDisplays.removeAll(keepingCapacity: false)
                return
            }
            guard case .completed(let selection) = outcome else {
                frozenDisplays.removeAll(keepingCapacity: false)
                return
            }
            guard ScreenshotTranslateSupport.isUsableRegion(selection.rect) else {
                frozenDisplays.removeAll(keepingCapacity: false)
                self.viewModel.showTransientFeedback(ScreenshotTranslateSupport.emptyRegionCopy)
                return
            }
            let cropped: CGImage?
            if let fromFrozen = RegionCaptureFallback.cropFromFrozenDisplays(frozenDisplays, rect: selection.rect) {
                cropped = fromFrozen
            } else {
                cropped = try? await self.regionCapturer.capture(rect: selection.rect)
            }
            frozenDisplays.removeAll(keepingCapacity: false)
            guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else { return }
            guard let cropped else {
                self.viewModel.showTransientFeedback(ScreenshotTranslateSupport.captureFailedCopy)
                return
            }
            guard self.loadedScreenshots.count < WeChatChatAnalysisSupport.maxScreenshots else {
                self.viewModel.showTransientFeedback(WeChatChatAnalysisSupport.tooManyScreenshotsCopy)
                return
            }
            let nextIndex = self.loadedScreenshots.count + 1
            self.appendImage(Self.downsample(cropped, maxDimension: 2_560), displayName: "框选截图 \(nextIndex)")
            self.markScreenshotsChanged()
            self.logger.event("wechat_chat_screenshots_imported", fields: [
                "source": "capture",
                "added": "1",
                "total": String(self.loadedScreenshots.count)
            ])
            self.viewModel.showTransientFeedback("已添加框选截图，点击“分析”即可推断意图。")
        }
    }

    public func removeScreenshot(id: UUID) {
        guard !isStopped, !viewModel.isBusy else { return }
        loadedScreenshots.removeAll { $0.id == id }
        viewModel.screenshots.removeAll { $0.id == id }
        markScreenshotsChanged()
    }

    public func moveScreenshot(id: UUID, direction: Int) {
        guard !isStopped, !viewModel.isBusy, direction != 0 else { return }
        guard let currentIndex = loadedScreenshots.firstIndex(where: { $0.id == id }) else { return }
        let targetIndex = currentIndex + (direction < 0 ? -1 : 1)
        guard targetIndex >= 0, targetIndex < loadedScreenshots.count else { return }
        loadedScreenshots.swapAt(currentIndex, targetIndex)
        viewModel.screenshots.swapAt(currentIndex, targetIndex)
        markScreenshotsChanged()
    }

    public func clearAll() {
        guard !isStopped else { return }
        cancelActiveWork()
        clearStateLocked()
        logger.event("wechat_chat_cleared", fields: [:])
    }

    public func analyze(editedTranscript: String?, userNote: String, redactSensitiveInfo: Bool) {
        guard !isStopped else { return }
        let trimmedEdited = editedTranscript?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasEditedText = (trimmedEdited?.isEmpty == false)
        guard !loadedScreenshots.isEmpty || hasEditedText else {
            viewModel.phase = .failed(
                message: "请先添加至少一张微信聊天截图",
                recoveryHint: "点击“选择截图…”、“粘贴剪贴板”、“框选截屏”，或展开文本框粘贴聊天记录。",
                showsOpenSettings: false
            )
            return
        }

        switch backendReadiness() {
        case .missingCloudKey:
            viewModel.phase = .failed(
                message: WeChatChatAnalysisSupport.missingCloudKeyCopy,
                recoveryHint: "配置完成后返回此窗口重新点击分析即可；你已添加的截图不会丢失。",
                showsOpenSettings: true
            )
            return
        case .localNotReady:
            viewModel.phase = .failed(
                message: WeChatChatAnalysisSupport.localBackendNotReadyCopy,
                recoveryHint: "启动 Ollama 并选择可用模型后返回重试；也可切换到 DeepSeek 云端。",
                showsOpenSettings: true
            )
            return
        case .ready:
            break
        }

        guard let activeAnalyzer = analyzer() else {
            viewModel.phase = .failed(
                message: WeChatChatAnalysisSupport.serviceUnavailableCopy,
                recoveryHint: "请检查应用后端设置并测试连接后重试。",
                showsOpenSettings: true
            )
            return
        }

        cancelActiveWork()
        taskGeneration &+= 1
        let generation = taskGeneration
        let imagesToExtract = loadedScreenshots.map(\.image)
        let needsOCR = !imagesToExtract.isEmpty && (viewModel.isOCRDirty || viewModel.extractedContext == nil)
        let existingContext = viewModel.extractedContext
        let screenshotIDs = loadedScreenshots.map(\.id)

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let context: ChatConversationContext?

            if needsOCR {
                self.viewModel.phase = .extractingOCR
                for index in self.viewModel.screenshots.indices {
                    self.viewModel.screenshots[index].status = .recognizing
                }
                do {
                    let extracted = try await self.extractor.extractContext(from: imagesToExtract)
                    guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else { return }
                    self.applyExtractionReports(extracted.screenshotReports, screenshotIDs: screenshotIDs)
                    self.viewModel.extractedContext = extracted
                    self.viewModel.isOCRDirty = false
                    self.viewModel.applyExtractedTranscript(extracted.formattedTranscript, force: trimmedEdited == nil)
                    context = extracted
                } catch is CancellationError {
                    return
                } catch let error as WeChatChatAnalysisError {
                    guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else { return }
                    for index in self.viewModel.screenshots.indices {
                        self.viewModel.screenshots[index].status = .failed(reason: error.uiSafeDescription)
                    }
                    self.logger.event("wechat_chat_ocr_failed", fields: [
                        "screenshot_count": String(imagesToExtract.count),
                        "status": Self.logStatus(for: error)
                    ])
                    self.viewModel.phase = .failed(
                        message: error.uiSafeDescription,
                        recoveryHint: "建议截取分辨率更高、文字更清晰的区域，或展开“查看或校对提取的聊天记录”手动粘贴文字后分析。",
                        showsOpenSettings: false
                    )
                    return
                } catch {
                    guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else { return }
                    for index in self.viewModel.screenshots.indices {
                        self.viewModel.screenshots[index].status = .failed(reason: WeChatChatAnalysisSupport.ocrFailedCopy)
                    }
                    self.logger.event("wechat_chat_ocr_failed", fields: [
                        "screenshot_count": String(imagesToExtract.count),
                        "status": "ocr_error"
                    ])
                    self.viewModel.phase = .failed(
                        message: WeChatChatAnalysisSupport.ocrFailedCopy,
                        recoveryHint: "请重新上传更清晰的微信聊天截图后重试。",
                        showsOpenSettings: false
                    )
                    return
                }
            } else {
                context = existingContext
            }

            let rawTranscript: String
            if let trimmedEdited, !trimmedEdited.isEmpty {
                rawTranscript = trimmedEdited
            } else if let context {
                rawTranscript = context.formattedTranscript
            } else {
                rawTranscript = self.viewModel.editableTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            guard !rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.viewModel.phase = .failed(
                    message: WeChatChatAnalysisSupport.noReadableChatContentCopy,
                    recoveryHint: "请上传更清晰的聊天截图，或手动补充聊天文字。",
                    showsOpenSettings: false
                )
                return
            }

            // Apply deterministic on-device privacy redaction before any backend call.
            var notices = context?.notices ?? []
            if context == nil && rawTranscript.filter({ !$0.isWhitespace }).count <= 16 {
                notices.append(ChatQualityNotice(
                    kind: .insufficientContext,
                    severity: .warning,
                    message: WeChatChatAnalysisSupport.insufficientContextNoticeCopy
                ))
            }

            let outgoingTranscript: String
            let outgoingNote: String
            let outgoingChatTitle: String?
            var redactionCount = 0
            if redactSensitiveInfo {
                let transcriptResult = ChatPrivacyRedactor.redact(rawTranscript)
                let noteResult = ChatPrivacyRedactor.redact(userNote)
                let titleResult = ChatPrivacyRedactor.redact(context?.chatTitle ?? "")
                outgoingTranscript = transcriptResult.redactedText
                outgoingNote = noteResult.redactedText
                outgoingChatTitle = titleResult.redactedText.isEmpty ? nil : titleResult.redactedText
                redactionCount = transcriptResult.replacementCount + noteResult.replacementCount + titleResult.replacementCount
                let combinedCategories = Array(Set(transcriptResult.detectedCategories + noteResult.detectedCategories + titleResult.detectedCategories))
                    .sorted { $0.rawValue < $1.rawValue }
                if redactionCount > 0 {
                    notices.append(ChatQualityNotice(
                        kind: .sensitiveContentRedacted,
                        severity: .info,
                        message: WeChatChatAnalysisSupport.sensitiveContentRedactedCopy(
                            count: redactionCount,
                            categories: combinedCategories
                        )
                    ))
                }
            } else {
                outgoingTranscript = rawTranscript
                outgoingNote = userNote
                outgoingChatTitle = context?.chatTitle
                let detectedTranscript = ChatPrivacyRedactor.detect(rawTranscript)
                let detectedNote = ChatPrivacyRedactor.detect(userNote)
                let detectedTitle = ChatPrivacyRedactor.detect(context?.chatTitle ?? "")
                if !detectedTranscript.isEmpty || !detectedNote.isEmpty || !detectedTitle.isEmpty {
                    notices.append(ChatQualityNotice(
                        kind: .sensitiveContentDetected,
                        severity: .warning,
                        message: WeChatChatAnalysisSupport.sensitiveContentDetectedNoticeCopy
                    ))
                }
            }

            let conversationKind = context?.conversationKind ?? .unknown
            self.viewModel.phase = .analyzing
            self.logger.event("wechat_chat_analysis_started", fields: [
                "screenshot_count": String(imagesToExtract.count),
                "message_count": String(context?.messages.count ?? 0),
                "conversation_kind": conversationKind.rawValue,
                "redaction_count": String(redactionCount),
                "redact_enabled": redactSensitiveInfo ? "true" : "false",
                "backend": self.viewModel.backendKind.rawValue
            ])

            do {
                let result = try await activeAnalyzer.analyzeWeChatChat(
                    transcript: outgoingTranscript,
                    conversationKind: conversationKind,
                    chatTitle: outgoingChatTitle,
                    notices: notices,
                    userNote: outgoingNote.isEmpty ? nil : outgoingNote
                )
                guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else { return }
                self.viewModel.phase = .completed(result)
            } catch is CancellationError {
                return
            } catch let error as WeChatChatAnalysisError {
                guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else { return }
                let needsSettings = error == .backendMissingCloudKey || error == .backendLocalNotReady || error == .serviceUnavailable
                self.logger.event("wechat_chat_analysis_failed", fields: [
                    "status": Self.logStatus(for: error),
                    "backend": self.viewModel.backendKind.rawValue
                ])
                self.viewModel.phase = .failed(
                    message: error.uiSafeDescription,
                    recoveryHint: needsSettings ? "请打开设置检查模型服务与 API Key 配置。" : "可重试一次，或补充更完整的上下文。",
                    showsOpenSettings: needsSettings
                )
            } catch let error as TranslationError {
                guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else { return }
                let needsSettings: Bool
                switch error {
                case .missingCredential, .unauthorized, .forbidden, .invalidConfiguration, .modelUnavailable:
                    needsSettings = true
                default:
                    needsSettings = false
                }
                self.logger.event("wechat_chat_analysis_failed", fields: [
                    "status": "backend_error",
                    "backend": self.viewModel.backendKind.rawValue
                ])
                self.viewModel.phase = .failed(
                    message: error.uiSafeDescription,
                    recoveryHint: needsSettings ? "请检查后端设置与凭据后再试。" : "请检查网络或本地模型状态后重试。",
                    showsOpenSettings: needsSettings
                )
            } catch let error as CaptureError {
                guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else { return }
                let message: String
                switch error {
                case .protected:
                    message = WeChatChatAnalysisSupport.protectedCaptureCopy
                default:
                    message = WeChatChatAnalysisSupport.serviceUnavailableCopy
                }
                self.logger.event("wechat_chat_analysis_failed", fields: [
                    "status": "capture_protected",
                    "backend": self.viewModel.backendKind.rawValue
                ])
                self.viewModel.phase = .failed(
                    message: message,
                    recoveryHint: "退出安全输入或解锁屏幕后再重试。",
                    showsOpenSettings: false
                )
            } catch {
                guard !Task.isCancelled, self.taskGeneration == generation, !self.isStopped else { return }
                self.logger.event("wechat_chat_analysis_failed", fields: [
                    "status": "unknown_error",
                    "backend": self.viewModel.backendKind.rawValue
                ])
                self.viewModel.phase = .failed(
                    message: WeChatChatAnalysisSupport.serviceUnavailableCopy,
                    recoveryHint: "请稍后重试，或切换翻译后端。",
                    showsOpenSettings: true
                )
            }
        }
    }

    public func copyReplySuggestion(id: UUID, text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            try pasteboardWriter(text)
            viewModel.markReplyCopied(id: id)
        } catch {
            viewModel.showTransientFeedback("复制失败，请手动选中回复文字复制。")
        }
    }

    public func openSettings() {
        onOpenSettings?()
    }

    public func closeAssistant() {
        dismiss()
    }

    // MARK: - Helpers

    private func appendImage(_ image: CGImage, displayName: String) {
        let id = UUID()
        let thumb = Self.makeThumbnail(from: image, maxDimension: 224)
        loadedScreenshots.append(LoadedScreenshot(
            id: id,
            displayName: displayName,
            image: image,
            thumbnail: thumb
        ))
        viewModel.screenshots.append(WeChatScreenshotDraft(
            id: id,
            displayName: displayName,
            thumbnail: thumb,
            status: .pending
        ))
    }

    private func markScreenshotsChanged() {
        viewModel.isOCRDirty = true
        viewModel.extractedContext = nil
        if loadedScreenshots.isEmpty {
            viewModel.resetTranscriptAndContext()
            if case .completed = viewModel.phase {
                viewModel.phase = .idle
            }
        } else {
            for index in viewModel.screenshots.indices {
                viewModel.screenshots[index].status = .pending
            }
            if case .completed = viewModel.phase {
                viewModel.phase = .idle
            }
        }
    }

    private func applyExtractionReports(
        _ reports: [ChatScreenshotExtractionReport],
        screenshotIDs: [UUID]
    ) {
        for report in reports {
            let zeroIndex = report.screenshotIndex - 1
            guard zeroIndex >= 0, zeroIndex < screenshotIDs.count else { continue }
            let targetID = screenshotIDs[zeroIndex]
            guard let draftIndex = viewModel.screenshots.firstIndex(where: { $0.id == targetID }) else {
                continue
            }
            switch report.status {
            case .good:
                viewModel.screenshots[draftIndex].status = .ready(messageCount: report.messageCount)
            case .lowConfidence:
                viewModel.screenshots[draftIndex].status = .lowQuality(messageCount: report.messageCount)
            case .empty, .failed, .tooSmall:
                viewModel.screenshots[draftIndex].status = .failed(reason: report.failureNote ?? "未能识别文字")
            }
        }
    }

    private func reportImportFeedback(added: Int, invalid: Int, tooLarge: Int, overflow: Int) {
        var parts: [String] = []
        if added > 0 {
            parts.append("已添加 \(added) 张截图")
        }
        if overflow > 0 {
            parts.append(WeChatChatAnalysisSupport.tooManyScreenshotsCopy)
        }
        if tooLarge > 0 {
            parts.append(WeChatChatAnalysisSupport.imageTooLargeCopy)
        }
        if invalid > 0 {
            parts.append(WeChatChatAnalysisSupport.invalidImageFileCopy)
        }
        if !parts.isEmpty {
            viewModel.showTransientFeedback(parts.joined(separator: "；"))
        }
    }

    private func cancelActiveWork() {
        taskGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        if viewModel.isBusy {
            viewModel.phase = .idle
        }
    }

    private func clearStateLocked() {
        loadedScreenshots.removeAll()
        viewModel.screenshots.removeAll()
        viewModel.resetTranscriptAndContext()
        viewModel.userNote = ""
        viewModel.phase = .idle
        viewModel.transientFeedback = nil
    }

    private static func logStatus(for error: WeChatChatAnalysisError) -> String {
        switch error {
        case .noScreenshots: return "no_screenshots"
        case .tooManyScreenshots: return "too_many"
        case .invalidImageFile: return "invalid_image"
        case .imageTooLarge: return "image_too_large"
        case .ocrFailed: return "ocr_failed"
        case .noReadableChatContent: return "no_readable_text"
        case .backendMissingCloudKey: return "missing_cloud_key"
        case .backendLocalNotReady: return "local_not_ready"
        case .serviceUnavailable: return "service_unavailable"
        case .emptyModelResponse: return "empty_model_response"
        case .cancelled: return "cancelled"
        }
    }

    public static func loadImage(from url: URL) throws -> CGImage {
        guard url.isFileURL else {
            throw WeChatChatAnalysisError.invalidImageFile
        }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile != false else {
            throw WeChatChatAnalysisError.invalidImageFile
        }
        if let fileSize = values?.fileSize, fileSize > WeChatChatAnalysisSupport.maxImageFileBytes {
            throw WeChatChatAnalysisError.imageTooLarge
        }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw WeChatChatAnalysisError.invalidImageFile
        }
        guard data.count <= WeChatChatAnalysisSupport.maxImageFileBytes else {
            throw WeChatChatAnalysisError.imageTooLarge
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw WeChatChatAnalysisError.invalidImageFile
        }
        return downsample(cgImage, maxDimension: 2_560)
    }

    private static func downsample(_ image: CGImage, maxDimension: Int) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > maxDimension, maxDimension > 0 else { return image }
        let scale = Double(maxDimension) / Double(longest)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    private static func makeThumbnail(from image: CGImage, maxDimension: Int) -> NSImage? {
        let scaled = downsample(image, maxDimension: maxDimension)
        return NSImage(cgImage: scaled, size: NSSize(width: scaled.width, height: scaled.height))
    }

    public static func readImagesFromGeneralPasteboard() -> [CGImage] {
        let pasteboard = NSPasteboard.general
        var result: [CGImage] = []

        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL] {
            for url in urls {
                if let loaded = try? loadImage(from: url) {
                    result.append(loaded)
                }
            }
            if !result.isEmpty {
                return result
            }
        }

        if let pngData = pasteboard.data(forType: .png),
           let source = CGImageSourceCreateWithData(pngData as CFData, nil),
           let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return [cgImage]
        }
        if let tiffData = pasteboard.data(forType: .tiff),
           let source = CGImageSourceCreateWithData(tiffData as CFData, nil),
           let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return [cgImage]
        }
        return []
    }

    @MainActor
    private static func defaultFilePicker() async -> [URL] {
        let panel = NSOpenPanel()
        panel.title = "选择微信聊天记录截图"
        panel.message = "可一次选择 1～8 张截图，图片仅在本机进行 OCR 识别。"
        panel.prompt = "导入截图"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        var contentTypes: [UTType] = [.png, .jpeg, .heic, .tiff]
        if let webp = UTType(filenameExtension: "webp") {
            contentTypes.append(webp)
        }
        panel.allowedContentTypes = contentTypes
        NSApplication.shared.activate()
        let response = panel.runModal()
        guard response == .OK else { return [] }
        return panel.urls
    }
}
