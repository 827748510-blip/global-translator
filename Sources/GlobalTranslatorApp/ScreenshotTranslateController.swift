import AppKit
import Foundation
import GlobalTranslatorCapture
import GlobalTranslatorCore
import GlobalTranslatorUI
import UniformTypeIdentifiers

/// Hotkey → region overlay → ScreenCaptureKit crop → on-device Vision OCR
/// → the same `SelectionTranslating` path as 滑词翻译 → popover + optional copy.
@MainActor
public final class ScreenshotTranslateController {
    private let selector: any RegionSelectionPresenting
    private let capturer: any RegionScreenCapturing
    private let ocr: any RegionTextRecognizing
    private let popover: any SelectionPopoverControlling
    private let translatedImagePresenter: any ScreenshotTranslatedImagePresenting
    private let permissions: any PermissionControlling
    private let logger: any AppRuntimeLogger
    private let registrar: any HotkeyRegistering
    private let translator: () -> (any SelectionTranslating)?
    private let backendReadiness: () -> ScreenshotBackendReadiness
    private let pasteboardWriter: (String) throws -> Void
    private let mouseLocation: () -> CGPoint
    private let requestScreenCapture: () -> Void
    private let imageSaver: @Sendable (Data, URL) throws -> URL
    private let imageFileSaver: @Sendable (Data, URL, String) throws -> URL
    private let saveAsPanelPresenter: (@MainActor (URL, String) async -> URL?)?
    private let fileRevealer: @MainActor (String) -> Void
    private let imageCopier: @Sendable (Data) -> Void
    private let clipboardCoordinator: ClipboardBorrowCoordinator
    private weak var activeSaveAsPanel: NSSavePanel?

    private var shortcut: KeyboardShortcutSpec
    private var autoCopy = false
    private var backend: BackendKind = .deepSeekCloud
    private var optimizeMode: PromptOptimizeMode = .communicationPolish
    private var hotkeyEnabled = false
    private var runTask: Task<Void, Never>?
    private var translateTask: Task<Void, Never>?
    private var presentationGeneration: UInt64 = 0
    /// 每次截图（含选区流程）自增的身份。后台编码/写盘返回后据此丢弃过期结果，
    /// 避免上一轮截图覆盖新一轮的保存路径与剪贴板。
    private var captureGeneration: UInt64 = 0
    /// 保存截图 / 复制截图开关与目录（设置页可改）。
    private var saveImageEnabled = false
    private var copyImageEnabled = false
    private var saveDirectoryPath = AppConfiguration.defaultScreenshotSaveDirectory
    /// 最近一次成功落盘的截图路径；弹层用它显示「已保存到 …」。新一轮会清空。
    private var lastSavedImagePath: String?
    /// 本轮已经把截图放进剪贴板。自动复制译文必须让位，见 `autoCopyIfNeeded`。
    private var clipboardImageKept = false
    /// 原图替换翻译浮窗持有的最近一轮产物（新一轮截图或关闭时清空）。
    private var lastTranslatedImage: CGImage?
    private var lastTranslatedPNGData: Data?
    private var lastTranslatedText: String = ""
    private var lastTranslatedRect: CGRect = .zero
    private var isSavingTranslatedImage = false

    public var lastHotkeyError: String?
    public var onOpenSettings: (() -> Void)?
    public var onOptimizeModeChange: ((PromptOptimizeMode) -> Void)?
    public var onAnalyzeIntent: ((CGImage) -> Void)?
    public var isPopoverVisible: Bool { popover.isVisible }
    public var isTranslatedImageVisible: Bool { translatedImagePresenter.isVisible }
    public var isSelectingRegion: Bool { selector.isSelecting }

    public init(
        selector: any RegionSelectionPresenting,
        capturer: any RegionScreenCapturing,
        ocr: any RegionTextRecognizing,
        popover: any SelectionPopoverControlling,
        permissions: any PermissionControlling,
        logger: any AppRuntimeLogger,
        registrar: any HotkeyRegistering,
        translator: @escaping () -> (any SelectionTranslating)?,
        backendReadiness: @escaping () -> ScreenshotBackendReadiness,
        pasteboardWriter: @escaping (String) throws -> Void = { text in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else {
                throw SelectionCopyError.writeFailed
            }
        },
        mouseLocation: @escaping () -> CGPoint = { NSEvent.mouseLocation },
        requestScreenCapture: @escaping () -> Void = {},
        shortcut: KeyboardShortcutSpec = .screenshotTranslateDefault,
        imageSaver: @escaping @Sendable (Data, URL) throws -> URL = { data, directory in
            try ScreenshotImageIO.save(pngData: data, to: directory)
        },
        imageFileSaver: @escaping @Sendable (Data, URL, String) throws -> URL = { data, directory, filename in
            try ScreenshotImageIO.save(pngData: data, to: directory, filename: filename)
        },
        saveAsPanelPresenter: (@MainActor (URL, String) async -> URL?)? = nil,
        fileRevealer: @escaping @MainActor (String) -> Void = ScreenshotTranslateController.revealInFinder,
        imageCopier: @escaping @Sendable (Data) -> Void = { data in
            ScreenshotImageIO.copyToClipboard(pngData: data)
        },
        clipboardCoordinator: ClipboardBorrowCoordinator = .shared,
        translatedImagePresenter: any ScreenshotTranslatedImagePresenting = NullScreenshotTranslatedImagePresenter()
    ) {
        self.selector = selector
        self.capturer = capturer
        self.ocr = ocr
        self.popover = popover
        self.translatedImagePresenter = translatedImagePresenter
        self.permissions = permissions
        self.logger = logger
        self.registrar = registrar
        self.translator = translator
        self.backendReadiness = backendReadiness
        self.pasteboardWriter = pasteboardWriter
        self.mouseLocation = mouseLocation
        self.requestScreenCapture = requestScreenCapture
        self.shortcut = shortcut
        self.imageSaver = imageSaver
        self.imageFileSaver = imageFileSaver
        self.saveAsPanelPresenter = saveAsPanelPresenter
        self.fileRevealer = fileRevealer
        self.imageCopier = imageCopier
        self.clipboardCoordinator = clipboardCoordinator
        popover.onUserDismiss = { [weak self] in
            self?.cancelPresentation()
        }
        popover.onTranslate = { [weak self] in
            self?.retryCurrent()
        }
        popover.onOptimize = { [weak self] in
            self?.performOptimizeCurrent()
        }
        popover.onOptimizeModeChange = { [weak self] mode in
            self?.handleOptimizeModeChange(mode)
        }
        popover.onRevealSavedImage = { [weak self] path in
            self?.fileRevealer(path)
        }
        popover.onOpenSettings = { [weak self] in
            self?.onOpenSettings?()
        }
        popover.optimizeMode = optimizeMode
        translatedImagePresenter.onCopyImage = { [weak self] in
            self?.copyCurrentTranslatedImage()
        }
        translatedImagePresenter.onSaveImage = { [weak self] in
            self?.saveCurrentTranslatedImage(saveAs: false)
        }
        translatedImagePresenter.onSaveImageAs = { [weak self] in
            self?.saveCurrentTranslatedImage(saveAs: true)
        }
        translatedImagePresenter.onCopyText = { [weak self] in
            self?.copyCurrentTranslatedText()
        }
        translatedImagePresenter.onRevealSavedImage = { [weak self] path in
            self?.fileRevealer(path)
        }
        translatedImagePresenter.onDismiss = { [weak self] in
            self?.clearTranslatedImageState()
        }
    }

    public func setBackend(_ kind: BackendKind) {
        backend = kind
    }

    public func setOptimizeMode(_ mode: PromptOptimizeMode) {
        optimizeMode = mode
        popover.optimizeMode = mode
    }

    public func setAutoCopy(_ enabled: Bool) {
        autoCopy = enabled
    }

    public func setSaveImage(_ enabled: Bool) {
        saveImageEnabled = enabled
    }

    public func setCopyImage(_ enabled: Bool) {
        copyImageEnabled = enabled
    }

    public func setSaveDirectory(_ path: String) {
        saveDirectoryPath = AppConfiguration.normalizedScreenshotSaveDirectory(path)
    }

    public static func revealInFinder(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let fileURL = URL(fileURLWithPath: trimmed)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        } else {
            let fallback = ScreenshotImageIO.existingDirectoryOrAncestor(for: fileURL.deletingLastPathComponent())
            NSWorkspace.shared.open(fallback)
        }
    }

    public func startHotkey() {
        hotkeyEnabled = true
        do {
            try registrar.register(
                id: ScreenshotTranslateSupport.hotkeyID,
                shortcut: shortcut,
                handler: { [weak self] in self?.handleHotkey() }
            )
            lastHotkeyError = shortcut.conflictWarning
        } catch let error as HotkeyRegistrationError {
            lastHotkeyError = error.userMessage
            logger.event("screenshot_hotkey_failed", fields: ["reason": "register"])
        } catch {
            lastHotkeyError = HotkeyRegistrationError.failed.userMessage
            logger.event("screenshot_hotkey_failed", fields: ["reason": "register"])
        }
    }

    public func stopHotkey() {
        hotkeyEnabled = false
        registrar.unregisterAll()
        selector.cancel()
        cancelActiveSaveAsPanel()
        cancelPresentation()
        translatedImagePresenter.dismiss()
        clearTranslatedImageState()
        popover.dismiss()
    }

    public func setHotkeySuspended(_ suspended: Bool) {
        if suspended {
            registrar.unregister(id: ScreenshotTranslateSupport.hotkeyID)
        } else if hotkeyEnabled {
            startHotkey()
        }
    }

    public func updateHotkey(_ spec: KeyboardShortcutSpec) {
        shortcut = spec
        guard hotkeyEnabled else {
            lastHotkeyError = spec.isValid ? spec.conflictWarning : HotkeyRegistrationError.invalid.userMessage
            return
        }
        startHotkey()
    }

    public func handleHotkey() {
        logger.event("screenshot_hotkey", fields: [:])
        if selector.isSelecting {
            selector.cancel()
        }
        cancelActiveSaveAsPanel()
        runTask?.cancel()
        cancelPresentation()
        translatedImagePresenter.dismiss()
        clearTranslatedImageState()
        if isCaptureProtected() {
            logger.event("screenshot_protected_blocked", fields: [:])
            popover.dismiss()
            return
        }
        runTask = Task { @MainActor [weak self] in
            await self?.runCaptureTranslate()
        }
    }

    public func handleProtectionState() {
        guard isCaptureProtected() else { return }
        if selector.isSelecting {
            selector.cancel()
        }
        cancelActiveSaveAsPanel()
        runTask?.cancel()
        runTask = nil
        cancelPresentation()
        translatedImagePresenter.dismiss()
        clearTranslatedImageState()
        popover.dismiss()
    }

    private func isCaptureProtected() -> Bool {
        let snap = permissions.snapshot
        return snap.secureInputEnabled || snap.sessionLocked
    }

    public func completeSelectionForTesting(_ outcome: RegionSelectionOutcome) async {
        await process(outcome, preCroppedImage: nil, capture: captureGeneration)
    }

    private func retryCurrent() {
        guard !isCaptureProtected() else {
            popover.dismiss()
            return
        }
        guard let current = popover.currentContent,
              !current.original.isEmpty else { return }
        let original = current.original
        let frame = current.screenFrame
        let preserveActions = current.allowsPromptOptimize || current.allowsRetranslate
        runTask?.cancel()
        runTask = Task { @MainActor [weak self] in
            await self?.presentTranslation(
                original: original,
                screenFrame: frame,
                preserveInteractiveActions: preserveActions
            )
        }
    }

    private func handleOptimizeModeChange(_ mode: PromptOptimizeMode) {
        guard optimizeMode != mode else { return }
        optimizeMode = mode
        popover.optimizeMode = mode
        onOptimizeModeChange?(mode)
        if let content = popover.currentContent,
           !content.original.isEmpty,
           content.showsOptimizeAction,
           content.status == .optimized || content.status == .optimizing,
           !isCaptureProtected() {
            presentOptimizeCurrent(
                original: content.original,
                screenFrame: content.screenFrame,
                bypassCache: false
            )
        }
    }

    private func performOptimizeCurrent() {
        guard !isCaptureProtected(),
              let content = popover.currentContent,
              !content.original.isEmpty,
              content.status != .optimizing,
              content.showsOptimizeAction else {
            return
        }
        let bypassCache = content.status == .optimized
        presentOptimizeCurrent(
            original: content.original,
            screenFrame: content.screenFrame,
            bypassCache: bypassCache
        )
    }

    private func presentOptimizeCurrent(
        original: String,
        screenFrame: CGRect,
        bypassCache: Bool
    ) {
        runTask?.cancel()
        runTask = nil
        cancelPresentation()
        guard !isCaptureProtected() else {
            popover.dismiss()
            return
        }
        let generation = presentationGeneration
        switch backendReadiness() {
        case .missingCloudKey:
            presentFailure(
                original: original,
                message: ScreenshotTranslateSupport.missingDeepSeekKeyCopy,
                screenFrame: screenFrame,
                showsOpenSettingsAction: true,
                preserveInteractiveActions: true
            )
            return
        case .localNotReady:
            presentFailure(
                original: original,
                message: ScreenshotTranslateSupport.localBackendNotReadyCopy,
                screenFrame: screenFrame,
                showsOpenSettingsAction: true,
                preserveInteractiveActions: true
            )
            return
        case .ready:
            break
        }
        popover.show(.optimizing(original: original, screenFrame: screenFrame))
        guard let activeTranslator = translator() else {
            presentFailure(
                original: original,
                message: SelectionTranslateSupport.optimizeUnavailableCopy,
                screenFrame: screenFrame,
                showsOpenSettingsAction: true,
                preserveInteractiveActions: true
            )
            return
        }
        let mode = optimizeMode
        let activeBackend = backend
        translateTask = Task { @MainActor [weak self] in
            do {
                let outcome = try await activeTranslator.optimizePromptStreaming(
                    original,
                    mode: mode,
                    bypassCache: bypassCache
                ) { [weak self] partial in
                    guard let self,
                          !Task.isCancelled,
                          self.presentationGeneration == generation,
                          !self.isCaptureProtected() else { return }
                    let cleaned = SelectionTranslateSupport.cleanPromptOptimization(partial, original: original)
                    guard !cleaned.isEmpty else { return }
                    self.popover.show(.optimizing(
                        original: original,
                        screenFrame: screenFrame,
                        message: cleaned
                    ))
                }
                guard let self, !Task.isCancelled, self.presentationGeneration == generation else { return }
                let text = SelectionTranslateSupport.cleanPromptOptimization(outcome.text, original: original)
                if text.isEmpty {
                    self.popover.show(.failed(
                        original: original,
                        message: SelectionTranslateSupport.optimizeFailedCopy,
                        screenFrame: screenFrame
                    ))
                    return
                }
                self.popover.show(.optimized(
                    original: original,
                    prompt: text,
                    screenFrame: screenFrame,
                    sourceWasTruncated: outcome.sourceWasTruncated
                ))
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled, self.presentationGeneration == generation else { return }
                self.logger.event("screenshot_optimize_failed", fields: [
                    "status": "error",
                    "mode": mode.rawValue,
                    "backend": activeBackend.rawValue
                ])
                let message: String
                if let selection = error as? SelectionTranslateError {
                    switch selection {
                    case .emptyResult, .optimizeEmptyResult:
                        message = SelectionTranslateSupport.optimizeFailedCopy
                    case .translatorUnavailable, .optimizeServiceUnavailable:
                        message = SelectionTranslateSupport.optimizeUnavailableCopy
                    case .noTranslationNeeded:
                        message = selection.uiSafeDescription
                    }
                } else {
                    message = self.describe(error)
                }
                self.popover.show(.failed(
                    original: original,
                    message: message,
                    screenFrame: screenFrame
                ))
            }
        }
    }

    private func runCaptureTranslate() async {
        captureGeneration &+= 1
        let capture = captureGeneration
        // 新一轮开始就清空上一轮的全部制品状态：权限缺失、空选区、截图失败都在
        // `handleImageArtifacts` 之前返回，残留会让弹层误报「截图已保存/已复制」。
        lastSavedImagePath = nil
        clipboardImageKept = false
        guard !isCaptureProtected() else {
            logger.event("screenshot_protected_blocked", fields: [:])
            popover.dismiss()
            return
        }
        if !permissions.snapshot.screenCaptureAuthorized {
            requestScreenCapture()
            guard permissions.snapshot.screenCaptureAuthorized else {
                logger.event("screenshot_permission_missing", fields: ["reason": "screenCapture"])
                presentFailure(
                    original: "",
                    message: ScreenshotTranslateSupport.missingScreenCaptureCopy,
                    showsOpenSettingsAction: true
                )
                return
            }
        }
        // 在任何遮罩窗口弹出与抢占焦点之前，先定格屏幕画面与实时窗口列表，
        // 确保 Chrome 扩展弹窗、右键菜单、悬停气泡等二级浮窗不会因失焦而消失。
        let preCapturedWindows = ScreenshotWindowDetector.onScreenWindows(
            primaryDisplayFrame: NSScreen.screens.first?.frame
        )
        var frozenDisplays: [FrozenDisplaySnapshot]
        do {
            let captured = try await capturer.captureFrozenDisplays()
            frozenDisplays = captured
        } catch is CancellationError {
            return
        } catch CaptureError.protected {
            logger.event("screenshot_protected_blocked", fields: [:])
            popover.dismiss()
            return
        } catch {
            frozenDisplays = []
        }
        guard !Task.isCancelled, isCurrent(capture) else {
            frozenDisplays.removeAll(keepingCapacity: false)
            return
        }
        guard !isCaptureProtected() else {
            frozenDisplays.removeAll(keepingCapacity: false)
            logger.event("screenshot_protected_blocked", fields: [:])
            popover.dismiss()
            return
        }
        let outcome = await selector.selectRegion(
            frozenDisplays: frozenDisplays,
            windowCandidates: preCapturedWindows
        )
        guard !Task.isCancelled else {
            frozenDisplays.removeAll(keepingCapacity: false)
            return
        }
        guard !isCaptureProtected() else {
            frozenDisplays.removeAll(keepingCapacity: false)
            logger.event("screenshot_protected_blocked", fields: [:])
            popover.dismiss()
            return
        }
        // 裁切目标选区后立刻释放全部多屏 6K 冻结图，避免跨越 OCR 与翻译全程常驻内存。
        let preCroppedImage: CGImage?
        if case .completed(let result) = outcome,
           ScreenshotTranslateSupport.isUsableRegion(result.rect) {
            preCroppedImage = RegionCaptureFallback.cropFromFrozenDisplays(frozenDisplays, rect: result.rect)
        } else {
            preCroppedImage = nil
        }
        frozenDisplays.removeAll(keepingCapacity: false)
        await process(outcome, preCroppedImage: preCroppedImage, capture: capture)
    }

    private func process(
        _ outcome: RegionSelectionOutcome,
        preCroppedImage: CGImage?,
        capture: UInt64
    ) async {
        guard !Task.isCancelled, isCurrent(capture) else { return }
        guard !isCaptureProtected() else {
            logger.event("screenshot_protected_blocked", fields: [:])
            popover.dismiss()
            return
        }
        switch outcome {
        case .cancelled:
            logger.event("screenshot_cancelled", fields: [:])
            return
        case .completed(let result):
            await process(result: result, preCroppedImage: preCroppedImage, capture: capture)
        }
    }

    private func process(
        result: ScreenshotSelectionResult,
        preCroppedImage: CGImage?,
        capture: UInt64
    ) async {
        let rect = result.rect
        guard !Task.isCancelled, isCurrent(capture) else { return }
        guard !isCaptureProtected() else {
            logger.event("screenshot_protected_blocked", fields: [:])
            popover.dismiss()
            return
        }
        guard ScreenshotTranslateSupport.isUsableRegion(rect) else {
            logger.event("screenshot_region_empty", fields: [:])
            presentFailure(
                original: "",
                message: ScreenshotTranslateSupport.emptyRegionCopy,
                screenFrame: rect
            )
            return
        }
        let pipelineStartedAt = ProcessInfo.processInfo.systemUptime
        let cleanImage: CGImage
        if let preCroppedImage {
            cleanImage = preCroppedImage
        } else {
            do {
                cleanImage = try await capturer.capture(rect: rect)
                try Task.checkCancellation()
            } catch is CancellationError {
                return
            } catch CaptureError.protected {
                logger.event("screenshot_protected_blocked", fields: [:])
                popover.dismiss()
                return
            } catch {
                logger.event("screenshot_capture_failed", fields: ["status": "error"])
                presentFailure(
                    original: "",
                    message: ScreenshotTranslateSupport.captureFailedCopy,
                    screenFrame: rect
                )
                return
            }
        }
        let captureMS = Self.elapsedMilliseconds(since: pipelineStartedAt)
        guard isCurrent(capture) else { return }
        guard !isCaptureProtected() else {
            popover.dismiss()
            return
        }

        switch result.action {
        case .copyImage:
            let exportImage = await compositedImage(cleanImage, result: result)
            guard isCurrent(capture), !isCaptureProtected() else { return }
            guard let data = await ScreenshotImageIO.pngDataOffMain(exportImage) else {
                presentFailure(
                    original: "",
                    message: ScreenshotTranslateSupport.captureFailedCopy,
                    screenFrame: rect
                )
                return
            }
            guard isCurrent(capture), !isCaptureProtected() else { return }
            await clipboardCoordinator.withMainActorExclusiveAccess {
                guard self.isCurrent(capture), !self.isCaptureProtected() else { return }
                self.imageCopier(data)
                self.clipboardImageKept = true
                self.logger.event("screenshot_copied", fields: [
                    "annotated": result.annotations.isEmpty ? "false" : "true"
                ])
            }
            return

        case .saveImage:
            let exportImage = await compositedImage(cleanImage, result: result)
            guard isCurrent(capture), !isCaptureProtected() else { return }
            guard let data = await ScreenshotImageIO.pngDataOffMain(exportImage) else {
                logger.event("screenshot_save_failed", fields: ["status": "encode"])
                presentFailure(
                    original: "",
                    message: ScreenshotTranslateSupport.saveImageFailedCopy,
                    screenFrame: rect
                )
                return
            }
            guard isCurrent(capture) else { return }
            let directory = URL(fileURLWithPath: saveDirectoryPath, isDirectory: true)
            do {
                let savedPath = try await saveImageData(data, to: directory).path
                guard isCurrent(capture) else { return }
                lastSavedImagePath = savedPath
                logger.event("screenshot_saved", fields: [
                    "annotated": result.annotations.isEmpty ? "false" : "true"
                ])
                presentNoTranslationNeeded(
                    original: "",
                    message: ScreenshotTranslateSupport.savedImageCopy,
                    screenFrame: rect
                )
            } catch {
                guard isCurrent(capture) else { return }
                logger.event("screenshot_save_failed", fields: ["status": "error"])
                presentFailure(
                    original: "",
                    message: ScreenshotTranslateSupport.saveImageFailedCopy,
                    screenFrame: rect
                )
            }
            return

        case .saveImageAs:
            let exportImage = await compositedImage(cleanImage, result: result)
            guard isCurrent(capture), !isCaptureProtected() else { return }
            guard let data = await ScreenshotImageIO.pngDataOffMain(exportImage) else {
                logger.event("screenshot_save_failed", fields: ["status": "encode", "mode": "save_as"])
                presentFailure(
                    original: "",
                    message: ScreenshotTranslateSupport.saveImageFailedCopy,
                    screenFrame: rect
                )
                return
            }
            guard isCurrent(capture), !isCaptureProtected() else { return }
            let initialDirectory = URL(fileURLWithPath: saveDirectoryPath, isDirectory: true)
            let defaultFilename = ScreenshotImageIO.defaultFilename()
            let destinationURL: URL?
            if let presenter = saveAsPanelPresenter {
                destinationURL = await presenter(initialDirectory, defaultFilename)
            } else {
                destinationURL = await presentSystemSaveAsPanel(
                    initialDirectory: initialDirectory,
                    defaultFilename: defaultFilename
                )
            }
            guard isCurrent(capture), !isCaptureProtected() else { return }
            guard let destinationURL else {
                logger.event("screenshot_save_as_cancelled", fields: [:])
                return
            }
            let rawName = destinationURL.lastPathComponent
            let filename = destinationURL.pathExtension.isEmpty ? rawName + ".png" : rawName
            let targetDirectory = destinationURL.deletingLastPathComponent()
            do {
                let savedPath = try await saveImageFileData(data, to: targetDirectory, filename: filename).path
                guard isCurrent(capture) else { return }
                lastSavedImagePath = savedPath
                logger.event("screenshot_saved", fields: [
                    "annotated": result.annotations.isEmpty ? "false" : "true",
                    "mode": "save_as"
                ])
                presentNoTranslationNeeded(
                    original: "",
                    message: ScreenshotTranslateSupport.savedImageCopy,
                    screenFrame: rect
                )
            } catch {
                guard isCurrent(capture) else { return }
                logger.event("screenshot_save_failed", fields: ["status": "error", "mode": "save_as"])
                presentFailure(
                    original: "",
                    message: ScreenshotTranslateSupport.saveImageFailedCopy,
                    screenFrame: rect
                )
            }
            return

        case .extractText:
            await handleExtractText(
                cleanImage: cleanImage,
                rect: rect,
                capture: capture,
                captureMS: captureMS,
                pipelineStartedAt: pipelineStartedAt
            )
            return

        case .analyzeIntent:
            logger.event("screenshot_intent_requested", fields: [:])
            if let onAnalyzeIntent {
                onAnalyzeIntent(cleanImage)
            } else {
                presentFailure(
                    original: "",
                    message: WeChatChatAnalysisSupport.serviceUnavailableCopy,
                    screenFrame: rect
                )
            }
            return

        case .translate:
            break
        }

        var preRecognizedText: (text: String, ocrMS: Int)?
        if translatedImagePresenter.supportsPresentation {
            switch await handleInPlaceImageTranslation(
                cleanImage: cleanImage,
                result: result,
                rect: rect,
                capture: capture,
                captureMS: captureMS,
                pipelineStartedAt: pipelineStartedAt
            ) {
            case .handled:
                return
            case .fallbackToText(let joinedText, let ocrMS):
                guard isCurrent(capture), !isCaptureProtected() else { return }
                preRecognizedText = (joinedText, ocrMS)
            }
        }

        if preRecognizedText == nil {
            popover.show(
                SelectionPopoverContent.loading(
                    original: "",
                    screenFrame: rect,
                    message: "正在识别文字…"
                ).asScreenshotResult()
            )
        }
        // 并发启动截图编码/保存/复制与 OCR 识别，缩短从框选完成到首屏结果的总耗时。
        // OCR 始终使用无标注原图，避免框线/文字备注干扰识别与翻译。
        let artifactTask = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.handleImageArtifacts(cleanImage, result: result, capture: capture)
        }
        let recognized: String
        let ocrMS: Int
        if let preRecognizedText {
            recognized = preRecognizedText.text
            ocrMS = preRecognizedText.ocrMS
        } else {
            let ocrStartedAt = ProcessInfo.processInfo.systemUptime
            do {
                recognized = try await ocr.recognizeJoinedText(image: cleanImage)
                try Task.checkCancellation()
            } catch is CancellationError {
                return
            } catch {
                if needsArtifactHintsBeforePresent {
                    await artifactTask.value
                }
                guard isCurrent(capture) else { return }
                let nsError = error as NSError
                logger.event("screenshot_ocr_failed", fields: [
                    "status": "error",
                    "domain": nsError.domain,
                    "code": String(nsError.code)
                ])
                presentFailure(
                    original: "",
                    message: ScreenshotTranslateSupport.ocrFailedCopy,
                    screenFrame: rect
                )
                return
            }
            ocrMS = Self.elapsedMilliseconds(since: ocrStartedAt)
        }
        guard isCurrent(capture) else { return }
        guard !isCaptureProtected() else {
            popover.dismiss()
            return
        }
        let text = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            if needsArtifactHintsBeforePresent {
                await artifactTask.value
            }
            guard isCurrent(capture) else { return }
            // 图里没有文字 = 没什么可翻的，不是失败：不弹红色，也不调模型。
            logger.event("screenshot_ocr_empty", fields: [:])
            presentNoTranslationNeeded(
                original: "",
                message: ScreenshotTranslateSupport.ocrEmptyCopy,
                screenFrame: rect
            )
            return
        }
        switch TextFilter.selectionDecision(text) {
        case .skip:
            if needsArtifactHintsBeforePresent {
                await artifactTask.value
            }
            guard isCurrent(capture) else { return }
            // 只识别到 URL / 版本号 / 快捷键这类不可译内容：同样属于「无需翻译」。
            logger.event("screenshot_not_translatable", fields: [:])
            presentNoTranslationNeeded(
                original: text,
                message: ScreenshotTranslateSupport.notTranslatableCopy,
                screenFrame: rect
            )
        case .alreadyTargetLanguage:
            // 双向互译：截图识别出的简体中文也翻译成英文，不再只提示「已是中文」。
            await presentTranslation(
                original: text,
                screenFrame: rect,
                artifactTask: artifactTask,
                captureMS: captureMS,
                ocrMS: ocrMS,
                pipelineStartedAt: pipelineStartedAt
            )
        case .noTranslationNeeded:
            if needsArtifactHintsBeforePresent {
                await artifactTask.value
            }
            guard isCurrent(capture) else { return }
            presentNoTranslationNeeded(original: text, screenFrame: rect)
        case .translate:
            await presentTranslation(
                original: text,
                screenFrame: rect,
                artifactTask: artifactTask,
                captureMS: captureMS,
                ocrMS: ocrMS,
                pipelineStartedAt: pipelineStartedAt
            )
        }
    }

    private enum InPlaceTranslationOutcome {
        case handled
        case fallbackToText(joinedText: String, ocrMS: Int)
    }

    private func preserveOriginalImageArtifacts(
        _ cleanImage: CGImage,
        result: ScreenshotSelectionResult,
        capture: UInt64
    ) async {
        guard saveImageEnabled || copyImageEnabled else { return }
        if needsArtifactHintsBeforePresent {
            await handleImageArtifacts(cleanImage, result: result, capture: capture)
        } else {
            Task<Void, Never> { @MainActor [weak self] in
                guard let self else { return }
                await self.handleImageArtifacts(cleanImage, result: result, capture: capture)
            }
        }
    }

    /// 原图文字替换翻译：识别带归一化坐标的文字块，批量翻译后直接把译文回填到
    /// 截图对应位置上，并在原位置弹出可对比、复制、保存的译图浮窗。
    /// 若 OCR 未返回块坐标（含无字截图与旧版测试桩），返回 `.fallbackToText` 复用首次 OCR 结果，
    /// 避免二次调用完整 Vision OCR。
    private func handleInPlaceImageTranslation(
        cleanImage: CGImage,
        result: ScreenshotSelectionResult,
        rect: CGRect,
        capture: UInt64,
        captureMS: Int,
        pipelineStartedAt: TimeInterval
    ) async -> InPlaceTranslationOutcome {
        switch backendReadiness() {
        case .missingCloudKey:
            translatedImagePresenter.dismiss()
            await preserveOriginalImageArtifacts(cleanImage, result: result, capture: capture)
            guard isCurrent(capture) else { return .handled }
            presentFailure(
                original: "",
                message: ScreenshotTranslateSupport.missingDeepSeekKeyCopy,
                screenFrame: rect,
                showsOpenSettingsAction: true
            )
            return .handled
        case .localNotReady:
            translatedImagePresenter.dismiss()
            await preserveOriginalImageArtifacts(cleanImage, result: result, capture: capture)
            guard isCurrent(capture) else { return .handled }
            presentFailure(
                original: "",
                message: ScreenshotTranslateSupport.localBackendNotReadyCopy,
                screenFrame: rect,
                showsOpenSettingsAction: true
            )
            return .handled
        case .ready:
            break
        }

        guard let activeTranslator = translator() else {
            translatedImagePresenter.dismiss()
            await preserveOriginalImageArtifacts(cleanImage, result: result, capture: capture)
            guard isCurrent(capture) else { return .handled }
            presentFailure(
                original: "",
                message: ScreenshotTranslateSupport.translatorUnavailableCopy,
                screenFrame: rect,
                showsOpenSettingsAction: true
            )
            return .handled
        }

        popover.dismiss()
        translatedImagePresenter.showLoading(
            originalImage: cleanImage,
            screenFrame: rect,
            statusText: "正在识别并替换图片文字…"
        )

        let ocrStartedAt = ProcessInfo.processInfo.systemUptime
        let ocrResult: RegionOCRResult
        do {
            ocrResult = try await ocr.recognizeStructured(image: cleanImage)
            try Task.checkCancellation()
        } catch is CancellationError {
            return .handled
        } catch {
            guard isCurrent(capture) else { return .handled }
            translatedImagePresenter.dismiss()
            await preserveOriginalImageArtifacts(cleanImage, result: result, capture: capture)
            guard isCurrent(capture) else { return .handled }
            let nsError = error as NSError
            logger.event("screenshot_ocr_failed", fields: [
                "status": "error",
                "domain": nsError.domain,
                "code": String(nsError.code)
            ])
            presentFailure(
                original: "",
                message: ScreenshotTranslateSupport.ocrFailedCopy,
                screenFrame: rect
            )
            return .handled
        }
        let ocrMS = Self.elapsedMilliseconds(since: ocrStartedAt)
        guard isCurrent(capture) else { return .handled }
        guard !isCaptureProtected() else {
            translatedImagePresenter.dismiss()
            popover.dismiss()
            return .handled
        }

        if ocrResult.blocks.isEmpty {
            // 复用首次 OCR 结果（无论空文本或无块坐标文本），不再第二次跑完整 Vision OCR。
            translatedImagePresenter.dismiss()
            return .fallbackToText(joinedText: ocrResult.joinedText, ocrMS: ocrMS)
        }

        let translatableBlocks = ocrResult.blocks.filter { block in
            switch TextFilter.selectionDecision(block.text) {
            case .skip:
                return false
            case .translate, .alreadyTargetLanguage, .noTranslationNeeded:
                return true
            }
        }
        guard !translatableBlocks.isEmpty else {
            translatedImagePresenter.dismiss()
            await preserveOriginalImageArtifacts(cleanImage, result: result, capture: capture)
            guard isCurrent(capture) else { return .handled }
            logger.event("screenshot_not_translatable", fields: [:])
            presentNoTranslationNeeded(
                original: ocrResult.joinedText,
                message: ScreenshotTranslateSupport.notTranslatableCopy,
                screenFrame: rect
            )
            return .handled
        }

        let sourceTexts = translatableBlocks.map(\.text)
        let combined = sourceTexts.joined(separator: "\n")
        let direction = TextFilter.selectionDirection(combined) ?? .toChinese

        let translateStartedAt = ProcessInfo.processInfo.systemUptime
        let translatedTexts: [String]
        do {
            translatedTexts = try await activeTranslator.translateBlocks(sourceTexts, direction: direction)
            try Task.checkCancellation()
        } catch is CancellationError {
            return .handled
        } catch CaptureError.protected {
            translatedImagePresenter.dismiss()
            popover.dismiss()
            return .handled
        } catch {
            guard isCurrent(capture) else { return .handled }
            translatedImagePresenter.dismiss()
            await preserveOriginalImageArtifacts(cleanImage, result: result, capture: capture)
            guard isCurrent(capture) else { return .handled }
            if let selection = error as? SelectionTranslateError, selection == .noTranslationNeeded {
                presentNoTranslationNeeded(original: ocrResult.joinedText, screenFrame: rect)
                return .handled
            }
            logger.event("screenshot_translate_failed", fields: ["status": "error", "mode": "in_place"])
            presentFailure(
                original: ocrResult.joinedText,
                message: describe(error),
                screenFrame: rect
            )
            return .handled
        }
        let translateMS = Self.elapsedMilliseconds(since: translateStartedAt)
        guard isCurrent(capture), !isCaptureProtected() else {
            translatedImagePresenter.dismiss()
            return .handled
        }

        let renderBlocks: [ScreenshotTranslatedBlock] = zip(translatableBlocks, translatedTexts).map { block, translated in
            ScreenshotTranslatedBlock(
                boundingBox: block.boundingBox,
                originalText: block.text,
                translatedText: translated,
                lineCount: block.lineCount
            )
        }
        let joinedTranslated = translatedTexts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !joinedTranslated.isEmpty else {
            translatedImagePresenter.dismiss()
            await preserveOriginalImageArtifacts(cleanImage, result: result, capture: capture)
            guard isCurrent(capture) else { return .handled }
            presentFailure(
                original: ocrResult.joinedText,
                message: ScreenshotTranslateSupport.message(for: .emptyResult),
                screenFrame: rect
            )
            return .handled
        }

        let imageBox = SendableImage(image: cleanImage)
        let replacedBase = await Task.detached(priority: .userInitiated) {
            ScreenshotTranslatedImageRenderer.render(
                blocks: renderBlocks,
                onto: imageBox.image
            )
        }.value
        guard isCurrent(capture), !isCaptureProtected() else {
            translatedImagePresenter.dismiss()
            return .handled
        }

        let originalForDisplay = await compositedImage(cleanImage, result: result)
        let finalTranslatedImage = await compositedImage(replacedBase, result: result)
        guard isCurrent(capture), !isCaptureProtected() else {
            translatedImagePresenter.dismiss()
            return .handled
        }

        lastTranslatedImage = finalTranslatedImage
        lastTranslatedPNGData = nil
        lastTranslatedText = joinedTranslated
        lastTranslatedRect = rect

        let totalMS = Self.elapsedMilliseconds(since: pipelineStartedAt)
        logger.event("screenshot_timing", fields: [
            "capture_ms": String(captureMS),
            "ocr_ms": String(ocrMS),
            "translate_ms": String(translateMS),
            "total_ms": String(totalMS),
            "mode": "in_place",
            "block_count": String(renderBlocks.count)
        ])

        translatedImagePresenter.showTranslated(
            originalImage: originalForDisplay,
            translatedImage: finalTranslatedImage,
            originalText: ocrResult.joinedText,
            translatedText: joinedTranslated,
            screenFrame: rect,
            savedImagePath: lastSavedImagePath,
            statusHint: nil
        )

        if saveImageEnabled || copyImageEnabled {
            let encoded = await ScreenshotImageIO.pngDataOffMain(finalTranslatedImage)
            guard isCurrent(capture), !isCaptureProtected() else { return .handled }
            if let encoded {
                lastTranslatedPNGData = encoded
                if saveImageEnabled {
                    let directory = URL(fileURLWithPath: saveDirectoryPath, isDirectory: true)
                    do {
                        let savedPath = try await saveImageData(encoded, to: directory).path
                        guard isCurrent(capture) else { return .handled }
                        lastSavedImagePath = savedPath
                        translatedImagePresenter.updateSavedImagePath(savedPath)
                        logger.event("screenshot_saved", fields: ["mode": "in_place"])
                    } catch {
                        guard isCurrent(capture) else { return .handled }
                        translatedImagePresenter.updateSaveState(isSaving: false, feedback: .failed)
                        logger.event("screenshot_save_failed", fields: ["status": "error", "mode": "in_place"])
                    }
                }
                if copyImageEnabled {
                    await clipboardCoordinator.withMainActorExclusiveAccess {
                        guard self.isCurrent(capture), !self.isCaptureProtected() else { return }
                        self.imageCopier(encoded)
                        self.clipboardImageKept = true
                        self.logger.event("screenshot_copied", fields: ["mode": "in_place"])
                    }
                }
            } else if saveImageEnabled {
                translatedImagePresenter.updateSaveState(isSaving: false, feedback: .failed)
                logger.event("screenshot_save_failed", fields: ["status": "encode", "mode": "in_place"])
            }
        }

        if autoCopy && !clipboardImageKept {
            let generation = presentationGeneration
            if clipboardCoordinator.tryAcquire() {
                defer { clipboardCoordinator.release() }
                performAutoCopyIfAllowed(joinedTranslated, generation: generation)
            } else {
                await clipboardCoordinator.withMainActorExclusiveAccess {
                    self.performAutoCopyIfAllowed(joinedTranslated, generation: generation)
                }
            }
        }
        return .handled
    }

    private func copyCurrentTranslatedImage() {
        guard let image = lastTranslatedImage, !isCaptureProtected() else { return }
        let capture = captureGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let data: Data?
            if let cached = self.lastTranslatedPNGData {
                data = cached
            } else {
                data = await ScreenshotImageIO.pngDataOffMain(image)
                if self.isCurrent(capture), let data {
                    self.lastTranslatedPNGData = data
                }
            }
            guard self.isCurrent(capture), !self.isCaptureProtected(), let data else {
                self.translatedImagePresenter.updateCopyFeedback(.failed, target: .image)
                return
            }
            await self.clipboardCoordinator.withMainActorExclusiveAccess {
                guard self.isCurrent(capture), !self.isCaptureProtected() else { return }
                self.imageCopier(data)
                self.clipboardImageKept = true
                self.translatedImagePresenter.updateCopyFeedback(.copied, target: .image)
                self.logger.event("screenshot_copied", fields: ["mode": "in_place_manual"])
            }
        }
    }

    private func saveCurrentTranslatedImage(saveAs: Bool) {
        guard !isSavingTranslatedImage,
              let image = lastTranslatedImage,
              !isCaptureProtected() else { return }
        isSavingTranslatedImage = true
        let capture = captureGeneration
        translatedImagePresenter.updateSaveState(isSaving: true, feedback: .idle)
        Task { @MainActor [weak self] in
            guard let self else { return }
            var finalFeedback: ScreenshotTranslatedSaveFeedback = .idle
            defer {
                if self.captureGeneration == capture {
                    self.isSavingTranslatedImage = false
                    if self.lastTranslatedImage != nil {
                        self.translatedImagePresenter.updateSaveState(isSaving: false, feedback: finalFeedback)
                    }
                }
            }
            let data: Data?
            if let cached = self.lastTranslatedPNGData {
                data = cached
            } else {
                data = await ScreenshotImageIO.pngDataOffMain(image)
                if self.isCurrent(capture), let data {
                    self.lastTranslatedPNGData = data
                }
            }
            guard self.isCurrent(capture), !self.isCaptureProtected() else { return }
            guard let data else {
                finalFeedback = .failed
                self.logger.event("screenshot_save_failed", fields: ["status": "encode", "mode": "in_place_manual"])
                return
            }
            let initialDirectory = URL(fileURLWithPath: self.saveDirectoryPath, isDirectory: true)
            if saveAs {
                let defaultFilename = ScreenshotImageIO.defaultFilename()
                self.translatedImagePresenter.setModalSavePresented(true)
                let destinationURL: URL?
                do {
                    defer { self.translatedImagePresenter.setModalSavePresented(false) }
                    if let presenter = self.saveAsPanelPresenter {
                        destinationURL = await presenter(initialDirectory, defaultFilename)
                    } else {
                        destinationURL = await self.presentSystemSaveAsPanel(
                            initialDirectory: initialDirectory,
                            defaultFilename: defaultFilename
                        )
                    }
                }
                guard self.isCurrent(capture), !self.isCaptureProtected() else { return }
                guard let destinationURL else {
                    self.logger.event("screenshot_save_as_cancelled", fields: ["mode": "in_place_save_as"])
                    return
                }
                let rawName = destinationURL.lastPathComponent
                let filename = destinationURL.pathExtension.isEmpty ? rawName + ".png" : rawName
                let targetDirectory = destinationURL.deletingLastPathComponent()
                do {
                    let savedPath = try await self.saveImageFileData(data, to: targetDirectory, filename: filename).path
                    guard self.isCurrent(capture) else { return }
                    self.lastSavedImagePath = savedPath
                    self.translatedImagePresenter.updateSavedImagePath(savedPath)
                    finalFeedback = .saved
                    self.logger.event("screenshot_saved", fields: ["mode": "in_place_save_as"])
                } catch {
                    guard self.isCurrent(capture) else { return }
                    finalFeedback = .failed
                    self.logger.event("screenshot_save_failed", fields: ["status": "error", "mode": "in_place_save_as"])
                }
            } else {
                do {
                    let savedPath = try await self.saveImageData(data, to: initialDirectory).path
                    guard self.isCurrent(capture) else { return }
                    self.lastSavedImagePath = savedPath
                    self.translatedImagePresenter.updateSavedImagePath(savedPath)
                    finalFeedback = .saved
                    self.logger.event("screenshot_saved", fields: ["mode": "in_place_manual"])
                } catch {
                    guard self.isCurrent(capture) else { return }
                    finalFeedback = .failed
                    self.logger.event("screenshot_save_failed", fields: ["status": "error", "mode": "in_place_manual"])
                }
            }
        }
    }

    private func copyCurrentTranslatedText() {
        let text = lastTranslatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isCaptureProtected() else { return }
        let capture = captureGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.clipboardCoordinator.withMainActorExclusiveAccess {
                guard self.isCurrent(capture), !self.isCaptureProtected() else { return }
                do {
                    try self.pasteboardWriter(text)
                    self.translatedImagePresenter.updateCopyFeedback(.copied, target: .text)
                } catch {
                    self.translatedImagePresenter.updateCopyFeedback(.failed, target: .text)
                }
            }
        }
    }

    private func clearTranslatedImageState() {
        lastTranslatedImage = nil
        lastTranslatedPNGData = nil
        lastTranslatedText = ""
        lastTranslatedRect = .zero
        isSavingTranslatedImage = false
    }

    /// 「提取文字」：仅对无标注原图做本地 Vision OCR，跳过翻译与不可译过滤，
    /// 自动写入剪贴板并在弹层展示完整结果（保留一键「翻译」和「复制文字」入口）。
    private func handleExtractText(
        cleanImage: CGImage,
        rect: CGRect,
        capture: UInt64,
        captureMS: Int,
        pipelineStartedAt: TimeInterval
    ) async {
        popover.show(
            SelectionPopoverContent.loading(
                original: "",
                screenFrame: rect,
                message: ScreenshotTranslateSupport.extractingTextCopy
            ).asScreenshotResult()
        )
        let ocrStartedAt = ProcessInfo.processInfo.systemUptime
        let recognized: String
        do {
            recognized = try await ocr.recognizeJoinedText(image: cleanImage)
            try Task.checkCancellation()
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(capture) else { return }
            let nsError = error as NSError
            logger.event("screenshot_ocr_failed", fields: [
                "status": "error",
                "domain": nsError.domain,
                "code": String(nsError.code)
            ])
            presentFailure(
                original: "",
                message: ScreenshotTranslateSupport.ocrFailedCopy,
                screenFrame: rect
            )
            return
        }
        let ocrMS = Self.elapsedMilliseconds(since: ocrStartedAt)
        guard isCurrent(capture) else { return }
        guard !isCaptureProtected() else {
            popover.dismiss()
            return
        }
        let text = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            logger.event("screenshot_ocr_empty", fields: [:])
            presentNoTranslationNeeded(
                original: "",
                message: ScreenshotTranslateSupport.ocrEmptyCopy,
                screenFrame: rect
            )
            return
        }
        var copySucceeded = false
        await clipboardCoordinator.withMainActorExclusiveAccess {
            guard self.isCurrent(capture), !self.isCaptureProtected() else { return }
            do {
                try self.pasteboardWriter(text)
                copySucceeded = true
            } catch {
                copySucceeded = false
            }
        }
        guard isCurrent(capture) else { return }
        guard !isCaptureProtected() else {
            popover.dismiss()
            return
        }
        let totalMS = Self.elapsedMilliseconds(since: pipelineStartedAt)
        logger.event("screenshot_text_extracted", fields: [
            "capture_ms": String(captureMS),
            "ocr_ms": String(ocrMS),
            "total_ms": String(totalMS),
            "copied": copySucceeded ? "true" : "false"
        ])
        let hint = copySucceeded
            ? ScreenshotTranslateSupport.extractedTextCopiedHint
            : ScreenshotTranslateSupport.extractedTextCopyFailedHint
        popover.show(
            SelectionPopoverContent.extractedText(
                text,
                screenFrame: rect,
                clipboardHint: hint
            )
        )
    }

    /// 「无需翻译」是独立成功状态：文案说明原因，弹层保持非失败样式。
    private func presentNoTranslationNeeded(
        original: String,
        message: String = SelectionTranslateSupport.noTranslationNeededCopy,
        screenFrame: CGRect,
        preserveInteractiveActions: Bool = false
    ) {
        popover.show(finalizePopoverContent(
            SelectionPopoverContent.noTranslationNeeded(
                original: original,
                screenFrame: screenFrame,
                message: message
            ),
            preserveInteractiveActions: preserveInteractiveActions
        ))
    }

    private func finalizePopoverContent(
        _ content: SelectionPopoverContent,
        preserveInteractiveActions: Bool
    ) -> SelectionPopoverContent {
        let resolved = preserveInteractiveActions ? content : content.asScreenshotResult()
        return withArtifactHints(resolved)
    }

    private var needsArtifactHintsBeforePresent: Bool {
        saveImageEnabled || (copyImageEnabled && autoCopy)
    }

    private nonisolated static func elapsedMilliseconds(since startUptime: TimeInterval) -> Int {
        max(0, Int(((ProcessInfo.processInfo.systemUptime - startUptime) * 1_000).rounded()))
    }

    private func presentTranslation(
        original: String,
        screenFrame: CGRect,
        artifactTask: Task<Void, Never>? = nil,
        captureMS: Int = 0,
        ocrMS: Int = 0,
        pipelineStartedAt: TimeInterval? = nil,
        preserveInteractiveActions: Bool = false
    ) async {
        cancelPresentation()
        guard !isCaptureProtected() else {
            logger.event("screenshot_protected_blocked", fields: [:])
            popover.dismiss()
            return
        }
        let generation = presentationGeneration
        switch backendReadiness() {
        case .missingCloudKey:
            if needsArtifactHintsBeforePresent {
                await artifactTask?.value
            }
            guard !Task.isCancelled, presentationGeneration == generation else { return }
            presentFailure(
                original: original,
                message: ScreenshotTranslateSupport.missingDeepSeekKeyCopy,
                screenFrame: screenFrame,
                showsOpenSettingsAction: true,
                preserveInteractiveActions: preserveInteractiveActions
            )
            return
        case .localNotReady:
            if needsArtifactHintsBeforePresent {
                await artifactTask?.value
            }
            guard !Task.isCancelled, presentationGeneration == generation else { return }
            presentFailure(
                original: original,
                message: ScreenshotTranslateSupport.localBackendNotReadyCopy,
                screenFrame: screenFrame,
                showsOpenSettingsAction: true,
                preserveInteractiveActions: preserveInteractiveActions
            )
            return
        case .ready:
            break
        }
        popover.show(finalizePopoverContent(
            SelectionPopoverContent.loading(original: original, screenFrame: screenFrame),
            preserveInteractiveActions: preserveInteractiveActions
        ))
        guard let translator = translator() else {
            if needsArtifactHintsBeforePresent {
                await artifactTask?.value
            }
            guard !Task.isCancelled, presentationGeneration == generation else { return }
            presentFailure(
                original: original,
                message: ScreenshotTranslateSupport.translatorUnavailableCopy,
                screenFrame: screenFrame,
                showsOpenSettingsAction: true,
                preserveInteractiveActions: preserveInteractiveActions
            )
            return
        }
        let translateStartedAt = ProcessInfo.processInfo.systemUptime
        translateTask = Task { @MainActor [weak self] in
            do {
                let outcome = try await translator.translateSelectionStreaming(original) { [weak self] partial in
                    guard let self,
                          !Task.isCancelled,
                          self.presentationGeneration == generation,
                          !self.isCaptureProtected() else { return }
                    let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    self.popover.show(self.finalizePopoverContent(
                        SelectionPopoverContent.loading(
                            original: original,
                            screenFrame: screenFrame,
                            message: trimmed
                        ),
                        preserveInteractiveActions: preserveInteractiveActions
                    ))
                }
                if self?.needsArtifactHintsBeforePresent == true {
                    await artifactTask?.value
                }
                guard let self, !Task.isCancelled, self.presentationGeneration == generation else { return }
                guard !self.isCaptureProtected() else {
                    self.popover.dismiss()
                    return
                }
                let translateMS = Self.elapsedMilliseconds(since: translateStartedAt)
                let totalMS = Self.elapsedMilliseconds(since: pipelineStartedAt ?? translateStartedAt)
                self.logger.event("screenshot_timing", fields: [
                    "capture_ms": String(captureMS),
                    "ocr_ms": String(ocrMS),
                    "translate_ms": String(translateMS),
                    "total_ms": String(totalMS)
                ])
                let text = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    self.presentFailure(
                        original: original,
                        message: ScreenshotTranslateSupport.message(for: .emptyResult),
                        screenFrame: screenFrame,
                        preserveInteractiveActions: preserveInteractiveActions
                    )
                    return
                }
                self.popover.show(self.finalizePopoverContent(
                    SelectionPopoverContent.translated(
                        original: original,
                        translation: text,
                        screenFrame: screenFrame,
                        sourceWasTruncated: outcome.sourceWasTruncated
                    ),
                    preserveInteractiveActions: preserveInteractiveActions
                ))
                if self.clipboardCoordinator.tryAcquire() {
                    defer { self.clipboardCoordinator.release() }
                    self.performAutoCopyIfAllowed(text, generation: generation)
                } else {
                    await self.clipboardCoordinator.withMainActorExclusiveAccess {
                        self.performAutoCopyIfAllowed(text, generation: generation)
                    }
                }
            } catch is CancellationError {
                return
            } catch CaptureError.protected {
                guard let self, self.presentationGeneration == generation else { return }
                self.popover.dismiss()
            } catch {
                if self?.needsArtifactHintsBeforePresent == true {
                    await artifactTask?.value
                }
                guard let self, !Task.isCancelled, self.presentationGeneration == generation else { return }
                if let selection = error as? SelectionTranslateError, selection == .noTranslationNeeded {
                    self.presentNoTranslationNeeded(
                        original: original,
                        screenFrame: screenFrame,
                        preserveInteractiveActions: preserveInteractiveActions
                    )
                    return
                }
                self.logger.event("screenshot_translate_failed", fields: ["status": "error"])
                self.presentFailure(
                    original: original,
                    message: self.describe(error),
                    screenFrame: screenFrame,
                    preserveInteractiveActions: preserveInteractiveActions
                )
            }
        }
    }

    private func presentFailure(
        original: String,
        message: String,
        screenFrame: CGRect? = nil,
        showsOpenSettingsAction: Bool = false,
        preserveInteractiveActions: Bool = false
    ) {
        let frame = screenFrame ?? SelectionTranslateSupport.fallbackFrame(at: mouseLocation())
        popover.show(finalizePopoverContent(
            SelectionPopoverContent.failed(
                original: original,
                message: message,
                screenFrame: frame,
                showsOpenSettingsAction: showsOpenSettingsAction
            ),
            preserveInteractiveActions: preserveInteractiveActions
        ))
    }

    /// 自动复制译文。「复制截图」刚把图片放进剪贴板的这一轮不覆盖：用户要的是
    /// 那张图，译文已经显示在弹层里，需要时点「拷贝」显式覆盖即可。
    private func performAutoCopyIfAllowed(_ text: String, generation: UInt64) {
        guard autoCopy,
              !clipboardImageKept,
              presentationGeneration == generation,
              !Task.isCancelled,
              !isCaptureProtected() else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try? pasteboardWriter(trimmed)
    }

    private func compositedImage(_ cleanImage: CGImage, result: ScreenshotSelectionResult) async -> CGImage {
        guard !result.annotations.isEmpty else { return cleanImage }
        let box = SendableImage(image: cleanImage)
        let annotations = result.annotations
        let pointSize = result.rect.size
        return await Task.detached(priority: .userInitiated) {
            ScreenshotAnnotationRenderer.render(
                annotations: annotations,
                onto: box.image,
                selectionPointSize: pointSize
            )
        }.value
    }

    /// 保存 / 复制截图（按开关）。PNG 编码与写盘都在后台：4K 截图在主线程编码
    /// 会把弹层和快捷键一起卡住。失败只记日志，不阻断翻译流程。
    /// 后台结果返回后必须重新确认本轮截图仍然有效，否则过期结果会覆盖新一轮的
    /// 保存路径、清空或改写剪贴板（`Task.detached` 不随旧 run 取消）。
    private func handleImageArtifacts(
        _ cleanImage: CGImage,
        result: ScreenshotSelectionResult,
        capture: UInt64
    ) async {
        lastSavedImagePath = nil
        clipboardImageKept = false
        guard saveImageEnabled || copyImageEnabled else { return }
        let exportImage = await compositedImage(cleanImage, result: result)
        guard isCurrent(capture) else { return }
        guard let data = await ScreenshotImageIO.pngDataOffMain(exportImage) else {
            if saveImageEnabled {
                logger.event("screenshot_save_failed", fields: ["status": "encode"])
            }
            return
        }
        guard isCurrent(capture) else { return }
        if saveImageEnabled {
            let directory = URL(fileURLWithPath: saveDirectoryPath, isDirectory: true)
            do {
                let savedPath = try await saveImageData(data, to: directory).path
                guard isCurrent(capture) else { return }
                lastSavedImagePath = savedPath
                logger.event("screenshot_saved", fields: [:])
            } catch {
                guard isCurrent(capture) else { return }
                logger.event("screenshot_save_failed", fields: ["status": "error"])
            }
        }
        if copyImageEnabled {
            guard isCurrent(capture), !isCaptureProtected() else { return }
            await clipboardCoordinator.withMainActorExclusiveAccess {
                guard self.isCurrent(capture), !self.isCaptureProtected() else { return }
                self.imageCopier(data)
                self.clipboardImageKept = true
                self.logger.event("screenshot_copied", fields: [:])
            }
        }
    }

    /// 注入的写盘动作本身是同步的，包一层后台任务，主线程只等结果。
    private func saveImageData(_ data: Data, to directory: URL) async throws -> URL {
        let saver = imageSaver
        return try await Task.detached(priority: .userInitiated) {
            try saver(data, directory)
        }.value
    }

    private func saveImageFileData(_ data: Data, to directory: URL, filename: String) async throws -> URL {
        let saver = imageFileSaver
        return try await Task.detached(priority: .userInitiated) {
            try saver(data, directory, filename)
        }.value
    }

    private func cancelActiveSaveAsPanel() {
        let panel = activeSaveAsPanel
        activeSaveAsPanel = nil
        panel?.cancel(nil)
    }

    private func presentSystemSaveAsPanel(initialDirectory: URL, defaultFilename: String) async -> URL? {
        cancelActiveSaveAsPanel()
        let panel = NSSavePanel()
        panel.title = "截图另存为"
        panel.prompt = "保存"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.directoryURL = ScreenshotImageIO.existingDirectoryOrAncestor(for: initialDirectory)
        panel.nameFieldStringValue = defaultFilename
        activeSaveAsPanel = panel
        NSApplication.shared.activate()
        return await withCheckedContinuation { continuation in
            var resumed = false
            panel.begin { [weak self, panel] response in
                guard !resumed else { return }
                resumed = true
                if let self, self.activeSaveAsPanel === panel {
                    self.activeSaveAsPanel = nil
                }
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }

    /// 弹层内容带上「已保存到 …」路径提示与剪贴板保护提示。
    private func withArtifactHints(_ content: SelectionPopoverContent) -> SelectionPopoverContent {
        var copy = content
        copy.savedImagePath = lastSavedImagePath
        // 只有「自动复制译文」开着才谈得上被压制，否则这句提示是噪音；保留已有显式提示（如提取文字自动复制提示）。
        if copy.clipboardHint == nil {
            copy.clipboardHint = clipboardImageKept && autoCopy
                ? SelectionTranslateSupport.clipboardImageKeptCopy
                : nil
        }
        return copy
    }

    /// 本轮截图是否仍然有效：被新一次截图取代或整个 run 已取消都算过期。
    private func isCurrent(_ capture: UInt64) -> Bool {
        capture == captureGeneration && !Task.isCancelled
    }

    private func cancelPresentation() {
        presentationGeneration &+= 1
        translateTask?.cancel()
        translateTask = nil
    }

    private func describe(_ error: Error) -> String {
        if let screenshot = error as? ScreenshotTranslateError {
            return ScreenshotTranslateSupport.message(for: screenshot)
        }
        if let selection = error as? SelectionTranslateError {
            return selection.uiSafeDescription
        }
        if let translation = error as? TranslationError {
            switch translation {
            case .invalidResponse, .invalidRequest:
                return ScreenshotTranslateSupport.message(for: .emptyResult)
            case .missingCredential:
                return ScreenshotTranslateSupport.missingDeepSeekKeyCopy
            case .networkFailure:
                return backend == .local
                    ? ScreenshotTranslateSupport.localBackendNotReadyCopy
                    : translation.uiSafeDescription
            default:
                return translation.uiSafeDescription
            }
        }
        if let safe = error as? UISafeError {
            return safe.uiSafeDescription
        }
        return UIFeedback.genericErrorMessage
    }
}
