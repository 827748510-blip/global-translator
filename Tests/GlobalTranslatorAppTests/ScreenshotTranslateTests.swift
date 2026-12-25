import AppKit
import Foundation
import os
import Testing
@testable import GlobalTranslatorApp
import GlobalTranslatorCapture
import GlobalTranslatorCore
import GlobalTranslatorEngine
import GlobalTranslatorRuntime
import GlobalTranslatorUI

/// 截图保存 / 复制动作现在在后台执行，注入的闭包必须是 `@Sendable`，不能再
/// 捕获可变局部变量。用一把锁把记录器封成线程安全的盒子。
final class ImageArtifactRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var savedDirectories: [URL] = []
    private var copiedPayloads = 0

    var saved: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return savedDirectories
    }

    var copiedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return copiedPayloads
    }

    func recordSave(_ directory: URL) {
        lock.lock()
        savedDirectories.append(directory)
        lock.unlock()
    }

    func recordCopy() {
        lock.lock()
        copiedPayloads += 1
        lock.unlock()
    }
}

/// 让第一次写盘卡住的后台保存器：用来模拟慢盘返回晚于下一次截图。
final class GatedImageSaver: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var saveCalls = 0
    private var copyCalls = 0

    var saveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return saveCalls
    }

    var copyCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return copyCalls
    }

    func save(in directory: URL) -> URL {
        lock.lock()
        saveCalls += 1
        let index = saveCalls
        lock.unlock()
        if index == 1 { gate.wait() }
        return directory.appendingPathComponent("shot-\(index).png")
    }

    func release() {
        gate.signal()
    }

    func recordCopy() {
        lock.lock()
        copyCalls += 1
        lock.unlock()
    }
}

@MainActor
@Suite(.serialized)
struct ScreenshotTranslateControllerTests {
    private func waitUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !condition(), ContinuousClock.now < deadline {
            await Task.yield()
            if condition() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }
    @Test
    func hotkeyCapturesOCRAndShowsTranslationWithoutAutoCopy() async throws {
        var copied: [String] = []
        let selector = FakeRegionSelector()
        let ocr = FakeRegionOCR()
        ocr.text = "Hello world"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"
        let registrar = RecordingHotkeyRegistrar()
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: registrar,
            translator: { translator },
            backendReadiness: { .ready },
            pasteboardWriter: { copied.append($0) }
        )
        controller.startHotkey()
        #expect(registrar.registered[ScreenshotTranslateSupport.hotkeyID] == .screenshotTranslateDefault)
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(selector.selectCount == 1)
        #expect(ocr.callCount == 1)
        #expect(translator.texts == ["Hello world"])
        #expect(popover.currentContent?.original == "Hello world")
        #expect(popover.currentContent?.displayTranslation == "你好，世界")
        #expect(popover.currentContent?.allowsCopy == true)
        #expect(popover.currentContent?.showsOptimizeAction == false)
        #expect(popover.currentContent?.showsTranslateAction == false)
        #expect(copied.isEmpty)
        controller.stopHotkey()
        #expect(registrar.registered.isEmpty)
        #expect(registrar.unregisterAllCount == 1)
    }

    @Test
    func autoCopyWritesTranslationWhenEnabled() async throws {
        var copied: [String] = []
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            pasteboardWriter: { copied.append($0) }
        )
        controller.setAutoCopy(true)
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(copied == ["你好，世界"])
    }

    @Test
    func missingScreenCaptureShowsExplicitMessage() async throws {
        let popover = FakeSelectionPopover()
        let selector = FakeRegionSelector()
        let permission = FakePermissionController(snapshot: PermissionSnapshot(
            accessibilityTrusted: true,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        ))
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(),
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: permission,
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready },
            requestScreenCapture: { _ = permission.requestScreenCapturePermission() }
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .failed }
        #expect(popover.currentContent?.displayTranslation == ScreenshotTranslateSupport.missingScreenCaptureCopy)
        #expect(selector.selectCount == 0)
        #expect(permission.screenCaptureRequestCount == 1)
    }

    @Test
    func emptyRegionShowsExplicitMessage() async throws {
        let selector = FakeRegionSelector()
        selector.result = .completed(CGRect(x: 10, y: 10, width: 2, height: 2))
        let popover = FakeSelectionPopover()
        let ocr = FakeRegionOCR()
        let logger = RecordingLogger()
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .failed }
        #expect(popover.currentContent?.displayTranslation == ScreenshotTranslateSupport.emptyRegionCopy)
        #expect(ocr.callCount == 0)
        #expect(logger.records.contains(where: { $0.0 == "screenshot_region_empty" }))
        #expect(!logger.records.contains(where: { $0.0 == "screenshot_cancelled" }))
    }

    @Test
    func emptyOCRIsNoTranslationInsteadOfFailure() async throws {
        // 截图里没有文字 = 没什么可翻的。旧行为弹红色「未识别到文字」，把正常
        // 结果报成了失败。
        let ocr = FakeRegionOCR()
        ocr.text = "   "
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        let logger = RecordingLogger()
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .noTranslationNeeded }
        #expect(popover.currentContent?.displayTranslation == ScreenshotTranslateSupport.ocrEmptyCopy)
        #expect(popover.currentContent?.allowsCopy == false)
        #expect(translator.texts.isEmpty)
        #expect(logger.records.contains(where: { $0.0 == "screenshot_ocr_empty" }))
    }

    @Test
    func untranslatableOCRTextIsNoTranslationInsteadOfFailure() async throws {
        // 只识别到 URL / 版本号这类内容：不可译，但不是失败。
        let ocr = FakeRegionOCR()
        ocr.text = "https://example.com/docs/getting-started"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        let logger = RecordingLogger()
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .noTranslationNeeded }
        #expect(popover.currentContent?.displayTranslation == ScreenshotTranslateSupport.notTranslatableCopy)
        #expect(popover.currentContent?.allowsCopy == true)
        #expect(translator.texts.isEmpty)
        #expect(logger.records.contains(where: { $0.0 == "screenshot_not_translatable" }))
    }

    @Test
    func copiedSourceEchoIsNoTranslationInsteadOfFailure() async throws {
        // 模型原样回传唯一的原文（专有名词）时，滑词早就按「无需翻译」处理；
        // 截图此前会走红色「翻译失败」。
        let ocr = FakeRegionOCR()
        ocr.text = "Hello world"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.error = SelectionTranslateError.noTranslationNeeded
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()
        try await waitUntil {
            popover.currentContent?.status == .translated
                || popover.currentContent?.status == .noTranslationNeeded
        }
        #expect(popover.currentContent?.status == .noTranslationNeeded)
        #expect(popover.currentContent?.displayTranslation == SelectionTranslateSupport.noTranslationNeededCopy)
    }

    @Test
    func ocrFailureShowsExplicitMessage() async throws {
        let ocr = FakeRegionOCR()
        ocr.error = CaptureError.ocrFailed
        let popover = FakeSelectionPopover()
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .failed }
        #expect(popover.currentContent?.displayTranslation == ScreenshotTranslateSupport.ocrFailedCopy)
    }

    @Test
    func captureFailureShowsExplicitMessage() async throws {
        let capturer = FakeRegionCapturer(image: nil)
        let popover = FakeSelectionPopover()
        let ocr = FakeRegionOCR()
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: capturer,
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .failed }
        #expect(popover.currentContent?.displayTranslation == ScreenshotTranslateSupport.captureFailedCopy)
        #expect(ocr.callCount == 0)
    }

    @Test
    func missingDeepSeekKeyMatchesSelectionCopy() async throws {
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .missingCloudKey }
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .failed }
        #expect(popover.currentContent?.displayTranslation == SelectionTranslateSupport.missingDeepSeekKeyCopy)
        #expect(translator.texts.isEmpty)
    }

    @Test
    func localBackendNotReadyShowsOllamaMessage() async throws {
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .localNotReady }
        )
        controller.setBackend(.local)
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .failed }
        #expect(popover.currentContent?.displayTranslation == ScreenshotTranslateSupport.localBackendNotReadyCopy)
        #expect(translator.texts.isEmpty)
    }

    @Test
    func translationFailureShowsFailedNotGenericServiceCopy() async throws {
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.error = SelectionTranslateError.emptyResult
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .failed }
        #expect(popover.currentContent?.displayTranslation == "翻译失败")
        #expect(popover.currentContent?.displayTranslation != "服务返回异常，请稍后重试")
    }

    @Test
    func cancelledRegionDoesNotShowPopover() async throws {
        let selector = FakeRegionSelector()
        selector.result = .cancelled
        let popover = FakeSelectionPopover()
        let logger = RecordingLogger()
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(),
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()
        try await waitUntil {
            selector.selectCount == 1
                && logger.records.contains(where: { $0.0 == "screenshot_cancelled" })
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(popover.shown.isEmpty)
        #expect(logger.records.contains(where: { $0.0 == "screenshot_cancelled" }))
        #expect(!logger.records.contains(where: { $0.0 == "screenshot_region_empty" }))
    }

    @Test
    func chineseOCRTranslatesToEnglish() async throws {
        // 双向互译：截图识别出的简体中文不再停在「已是中文」，而是译成英文。
        let ocr = FakeRegionOCR()
        ocr.text = "你好世界"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "Hello world"
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(translator.texts == ["你好世界"])
        #expect(popover.currentContent?.displayTranslation == "Hello world")
        #expect(popover.currentContent?.showsOptimizeAction == false)
        #expect(popover.currentContent?.showsTranslateAction == false)
    }

    @Test
    func savesAndCopiesScreenshotWhenEnabled() async throws {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/gt-shots", isDirectory: true)
        let recorder = ImageArtifactRecorder()
        let ocr = FakeRegionOCR()
        ocr.text = "Hello world"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            imageSaver: { _, dir in
                recorder.recordSave(dir)
                return dir.appendingPathComponent("shot.png")
            },
            imageCopier: { _ in recorder.recordCopy() }
        )
        controller.setSaveImage(true)
        controller.setCopyImage(true)
        controller.setSaveDirectory(directory.path)
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(recorder.saved == [directory])
        #expect(recorder.copiedCount == 1)
        // 落盘路径存原始绝对路径，弹层提示用 ~ 缩写。
        #expect(popover.currentContent?.savedImagePath == directory.path + "/shot.png")
        #expect(popover.currentContent?.savedImageHint == "已保存到 ~/Pictures/gt-shots/shot.png")
    }

    @Test
    func doesNotSaveOrCopyByDefault() async throws {
        let recorder = ImageArtifactRecorder()
        let ocr = FakeRegionOCR()
        ocr.text = "Hello world"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            imageSaver: { _, dir in
                recorder.recordSave(dir)
                return dir.appendingPathComponent("shot.png")
            },
            imageCopier: { _ in recorder.recordCopy() }
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(recorder.saved.isEmpty)
        #expect(recorder.copiedCount == 0)
        #expect(popover.currentContent?.savedImagePath == nil)
    }

    /// 复制截图 + 自动复制译文同时开着时，译文不能无声覆盖刚生成的截图：
    /// 图片留在剪贴板，弹层给出提示，译文由用户点「拷贝」显式复制。
    @Test
    func autoCopyDoesNotOverwriteCopiedScreenshot() async throws {
        var copiedText: [String] = []
        let recorder = ImageArtifactRecorder()
        let ocr = FakeRegionOCR()
        ocr.text = "Hello world"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            pasteboardWriter: { copiedText.append($0) },
            imageSaver: { _, dir in dir.appendingPathComponent("shot.png") },
            imageCopier: { _ in recorder.recordCopy() }
        )
        controller.setAutoCopy(true)
        controller.setCopyImage(true)
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(recorder.copiedCount == 1)
        #expect(copiedText.isEmpty)
        #expect(popover.currentContent?.clipboardHint == SelectionTranslateSupport.clipboardImageKeptCopy)
        // 译文仍然可以手动复制。
        #expect(popover.currentContent?.allowsCopy == true)
    }

    /// 只有自动复制开着、但没复制截图时，照旧自动复制译文（不产生提示）。
    @Test
    func autoCopyStillWritesWhenScreenshotWasNotCopied() async throws {
        var copiedText: [String] = []
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            pasteboardWriter: { copiedText.append($0) }
        )
        controller.setAutoCopy(true)
        controller.setSaveImage(true)
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(copiedText == ["你好，世界"])
        #expect(popover.currentContent?.clipboardHint == nil)
    }

    /// 上一轮截图失败（权限、空选区、截图错误）时，不能沿用上一轮的
    /// 「截图已复制」提示与保存路径。
    @Test
    func failedCaptureClearsPreviousArtifactHints() async throws {
        let popover = FakeSelectionPopover()
        let capturer = FakeRegionCapturer()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: capturer,
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            imageSaver: { _, dir in dir.appendingPathComponent("shot.png") },
            imageCopier: { _ in }
        )
        controller.setAutoCopy(true)
        controller.setSaveImage(true)
        controller.setCopyImage(true)
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(popover.currentContent?.savedImagePath != nil)
        #expect(popover.currentContent?.clipboardHint == SelectionTranslateSupport.clipboardImageKeptCopy)

        capturer.error = CaptureError.captureFailed
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .failed }
        #expect(popover.currentContent?.savedImagePath == nil)
        #expect(popover.currentContent?.clipboardHint == nil)
    }

    /// 慢盘写盘结果晚于下一次截图返回时，过期结果不能改写新一轮的保存路径与剪贴板。
    @Test
    func staleScreenshotArtifactsDoNotOverwriteNewCapture() async throws {
        let directory = FileManager.default.temporaryDirectory
        let saver = GatedImageSaver()
        defer { saver.release() }
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            imageSaver: { _, dir in saver.save(in: dir) },
            imageCopier: { _ in saver.recordCopy() }
        )
        controller.setSaveImage(true)
        controller.setCopyImage(true)
        controller.setSaveDirectory(directory.path)
        controller.handleHotkey()
        try await waitUntil { saver.saveCount == 1 }

        controller.handleHotkey()
        let expected = directory.path + "/shot-2.png"
        try await waitUntil { popover.currentContent?.savedImagePath == expected }
        // 第二轮截图只复制一次；此时第一轮仍卡在写盘。
        #expect(saver.copyCount == 1)

        saver.release()
        try await waitUntil { popover.currentContent?.status == .translated }
        try await Task.sleep(for: .milliseconds(50))
        #expect(popover.currentContent?.savedImagePath == expected)
        #expect(saver.copyCount == 1)
    }

    @Test
    func saveFailureDoesNotBlockTranslation() async throws {
        let ocr = FakeRegionOCR()
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"
        let logger = RecordingLogger()
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            imageSaver: { _, _ in throw ScreenshotImageIO.SaveError.pngEncodingFailed },
            imageCopier: { _ in }
        )
        controller.setSaveImage(true)
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(popover.currentContent?.displayTranslation == "你好，世界")
        #expect(popover.currentContent?.savedImagePath == nil)
        #expect(logger.records.contains { $0.0 == "screenshot_save_failed" })
    }

    @Test
    func hotkeyConflictIsSurfaced() {
        let registrar = RecordingHotkeyRegistrar()
        registrar.errorToThrow = .alreadyInUse
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: FakeRegionOCR(),
            popover: FakeSelectionPopover(),
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: registrar,
            translator: { nil },
            backendReadiness: { .ready }
        )
        controller.startHotkey()
        #expect(controller.lastHotkeyError == KeyboardShortcutSupport.alreadyInUseCopy)
    }

    @Test
    func secureInputAndSessionLockBlockScreenshotCapture() async {
        let state = OSAllocatedUnfairLock(initialState: (secure: true, locked: false))
        let perms = SystemPermissionController(snapshotProvider: {
            let current = state.withLock { $0 }
            return PermissionSnapshot(
                accessibilityTrusted: true,
                screenCaptureAuthorized: true,
                secureInputEnabled: current.secure,
                sessionLocked: current.locked
            )
        })
        let selector = FakeRegionSelector()
        let capturer = FakeRegionCapturer()
        let popover = FakeSelectionPopover()
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: capturer,
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: perms,
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { nil },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(!selector.isSelecting)
        #expect(!popover.isVisible)

        state.withLock { $0 = (secure: false, locked: true) }
        await controller.completeSelectionForTesting(.completed(CGRect(x: 0, y: 0, width: 100, height: 100)))
        #expect(!popover.isVisible)
    }

    @Test
    func artifactSaveOverlapsWithOCRAndCompletesBeforeTranslatedHints() async throws {
        let directory = FileManager.default.temporaryDirectory
        let saver = GatedImageSaver()
        defer { saver.release() }
        let ocr = FakeRegionOCR()
        ocr.text = "Parallel screenshot text"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "并行结果"
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            imageSaver: { _, dir in saver.save(in: dir) },
            imageCopier: { _ in }
        )
        controller.setSaveImage(true)
        controller.setSaveDirectory(directory.path)
        controller.handleHotkey()

        // OCR and loading state progress immediately without waiting for slow disk save.
        try await waitUntil { saver.saveCount == 1 && popover.currentContent?.status == .loading && popover.currentContent?.original == "Parallel screenshot text" }
        saver.release()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(popover.currentContent?.savedImagePath == directory.path + "/shot-1.png")
    }

    @Test
    func copyImageWithoutSaveOrAutoCopyCompletesAndLogsTiming() async throws {
        let recorder = ImageArtifactRecorder()
        let logger = RecordingLogger()
        let ocr = FakeRegionOCR()
        ocr.text = "Fast stream source"
        let popover = FakeSelectionPopover()
        let streamingTranslator = StreamingStubSelectionTranslator(
            partials: ["快速", "快速流式结果"],
            finalResult: "快速流式结果"
        )
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { streamingTranslator },
            backendReadiness: { .ready },
            imageCopier: { _ in recorder.recordCopy() }
        )
        controller.setCopyImage(true)
        controller.handleHotkey()

        try await waitUntil { popover.currentContent?.status == .translated }
        try await waitUntil { recorder.copiedCount == 1 }
        #expect(popover.currentContent?.displayTranslation == "快速流式结果")
        #expect(popover.currentContent?.allowsCopyOriginal == true)
        #expect(popover.shown.contains { $0.status == .loading && $0.displayTranslation == "快速" })
        let timing = try #require(logger.records.first { $0.0 == "screenshot_timing" })
        #expect(Int(timing.1["capture_ms"] ?? "") != nil)
        #expect(Int(timing.1["ocr_ms"] ?? "") != nil)
        #expect(Int(timing.1["translate_ms"] ?? "") != nil)
        #expect(Int(timing.1["total_ms"] ?? "") != nil)
    }

    @Test
    func copyActionWithAnnotationsCopiesCompositedPNGWithoutRunningOCR() async throws {
        let copiedImages = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let cleanImage = try #require(makeSolidTestImage(width: 120, height: 80))
        let cleanPNG = try #require(ScreenshotImageIO.pngData(cleanImage))
        let annotation = ScreenshotAnnotationItem(
            kind: .rectangle(rect: CGRect(x: 10, y: 10, width: 60, height: 40), lineWidth: 3),
            color: .red
        )
        let selector = FakeRegionSelector()
        selector.result = .completed(
            ScreenshotSelectionResult(
                rect: CGRect(x: 40, y: 80, width: 120, height: 80),
                annotations: [annotation],
                action: .copyImage
            )
        )
        let ocr = FakeRegionOCR()
        let popover = FakeSelectionPopover()
        let logger = RecordingLogger()
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(image: cleanImage),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready },
            imageCopier: { data in copiedImages.withLock { $0.append(data) } }
        )

        controller.handleHotkey()
        try await waitUntil { copiedImages.withLock { $0.count == 1 } }
        #expect(ocr.callCount == 0)
        #expect(!popover.isVisible)
        let copiedPayload = try #require(copiedImages.withLock { $0.first })
        #expect(copiedPayload != cleanPNG)
        let copiedEvent = try #require(logger.records.first { $0.0 == "screenshot_copied" })
        #expect(copiedEvent.1["annotated"] == "true")
    }

    @Test
    func saveActionWithAnnotationsSavesCompositedPNGAndShowsHintWithoutOCR() async throws {
        let savedPayloads = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let cleanImage = try #require(makeSolidTestImage(width: 120, height: 80))
        let cleanPNG = try #require(ScreenshotImageIO.pngData(cleanImage))
        let annotation = ScreenshotAnnotationItem(
            kind: .text(topLeft: CGPoint(x: 12, y: 68), text: "标注备注", fontSize: 15),
            color: .blue
        )
        let selector = FakeRegionSelector()
        selector.result = .completed(
            ScreenshotSelectionResult(
                rect: CGRect(x: 40, y: 80, width: 120, height: 80),
                annotations: [annotation],
                action: .saveImage
            )
        )
        let ocr = FakeRegionOCR()
        let popover = FakeSelectionPopover()
        let directory = FileManager.default.temporaryDirectory
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(image: cleanImage),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready },
            imageSaver: { data, dir in
                savedPayloads.withLock { $0.append(data) }
                return dir.appendingPathComponent("annotated-shot.png")
            }
        )
        controller.setSaveDirectory(directory.path)
        controller.handleHotkey()

        try await waitUntil { popover.currentContent?.status == .noTranslationNeeded }
        #expect(ocr.callCount == 0)
        let savedData = try #require(savedPayloads.withLock { $0.count == 1 ? $0.first : nil })
        #expect(savedData != cleanPNG)
        #expect(popover.currentContent?.displayTranslation == ScreenshotTranslateSupport.savedImageCopy)
        #expect(popover.currentContent?.savedImagePath == directory.path + "/annotated-shot.png")
    }

    @Test
    func saveAsActionSavesToChosenDestinationWithoutChangingDefaultAndRevealsInFinder() async throws {
        let savedDestinations = OSAllocatedUnfairLock<[(dir: URL, filename: String, data: Data)]>(initialState: [])
        let defaultSavedDirs = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let presenterInitialDirs = OSAllocatedUnfairLock<[URL]>(initialState: [])
        var revealedPaths: [String] = []
        let cleanImage = try #require(makeSolidTestImage(width: 100, height: 60))
        let cleanPNG = try #require(ScreenshotImageIO.pngData(cleanImage))
        let annotation = ScreenshotAnnotationItem(
            kind: .rectangle(rect: CGRect(x: 8, y: 8, width: 40, height: 30), lineWidth: 3),
            color: .red
        )
        let configuredDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-default-\(UUID().uuidString)", isDirectory: true)
        let chosenDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-save-as-\(UUID().uuidString)", isDirectory: true)
        let chosenURL = chosenDir.appendingPathComponent("custom-name")

        let selector = FakeRegionSelector()
        selector.result = .completed(
            ScreenshotSelectionResult(
                rect: CGRect(x: 40, y: 80, width: 100, height: 60),
                annotations: [annotation],
                action: .saveImageAs
            )
        )
        let popover = FakeSelectionPopover()
        let logger = RecordingLogger()
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(image: cleanImage),
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready },
            imageSaver: { _, dir in
                defaultSavedDirs.withLock { $0.append(dir) }
                return dir.appendingPathComponent("default-shot.png")
            },
            imageFileSaver: { data, dir, filename in
                savedDestinations.withLock { $0.append((dir: dir, filename: filename, data: data)) }
                return dir.appendingPathComponent(filename)
            },
            saveAsPanelPresenter: { initialDir, _ in
                presenterInitialDirs.withLock { $0.append(initialDir) }
                return chosenURL
            },
            fileRevealer: { revealedPaths.append($0) }
        )
        controller.setSaveDirectory(configuredDir.path)
        controller.handleHotkey()

        try await waitUntil { popover.currentContent?.status == .noTranslationNeeded }
        #expect(presenterInitialDirs.withLock { $0.map(\.path) } == [configuredDir.standardizedFileURL.path])
        let record = try #require(savedDestinations.withLock { $0.first })
        #expect(record.dir.standardizedFileURL.path == chosenDir.standardizedFileURL.path)
        #expect(record.filename == "custom-name.png")
        #expect(record.data != cleanPNG)
        let expectedPath = chosenDir.appendingPathComponent("custom-name.png").path
        #expect(popover.currentContent?.savedImagePath == expectedPath)
        #expect(popover.currentContent?.displayTranslation == ScreenshotTranslateSupport.savedImageCopy)

        popover.simulateRevealSavedImage()
        #expect(revealedPaths == [expectedPath])
        #expect(!popover.isVisible)

        // Subsequent instant save still uses the configured default directory.
        selector.result = .completed(
            ScreenshotSelectionResult(rect: CGRect(x: 40, y: 80, width: 100, height: 60), action: .saveImage)
        )
        controller.handleHotkey()
        try await waitUntil { defaultSavedDirs.withLock { $0.count == 1 } }
        #expect(defaultSavedDirs.withLock { $0.first?.standardizedFileURL.path } == configuredDir.standardizedFileURL.path)
    }

    @Test
    func saveAsCancellationReturnsSilentlyWithoutSavingOrShowingError() async throws {
        let savedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let cleanImage = try #require(makeSolidTestImage(width: 80, height: 60))
        let selector = FakeRegionSelector()
        selector.result = .completed(
            ScreenshotSelectionResult(rect: CGRect(x: 10, y: 20, width: 80, height: 60), action: .saveImageAs)
        )
        let popover = FakeSelectionPopover()
        let logger = RecordingLogger()
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(image: cleanImage),
            ocr: FakeRegionOCR(),
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready },
            imageFileSaver: { _, dir, filename in
                savedCount.withLock { $0 += 1 }
                return dir.appendingPathComponent(filename)
            },
            saveAsPanelPresenter: { _, _ in nil }
        )
        controller.handleHotkey()
        try await waitUntil { logger.records.contains { $0.0 == "screenshot_save_as_cancelled" } }
        #expect(savedCount.withLock { $0 } == 0)
        #expect(!popover.isVisible)
        #expect(popover.shown.isEmpty)
    }

    @Test
    func translateActionWithAnnotationsSendsCleanImageToOCRWhileExportingAnnotatedPNG() async throws {
        let copiedImages = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let cleanImage = try #require(makeSolidTestImage(width: 120, height: 80))
        let cleanPNG = try #require(ScreenshotImageIO.pngData(cleanImage))
        let annotation = ScreenshotAnnotationItem(
            kind: .arrow(start: CGPoint(x: 10, y: 20), end: CGPoint(x: 90, y: 60), lineWidth: 3),
            color: .green
        )
        let selector = FakeRegionSelector()
        selector.result = .completed(
            ScreenshotSelectionResult(
                rect: CGRect(x: 40, y: 80, width: 120, height: 80),
                annotations: [annotation],
                action: .translate
            )
        )
        let ocr = FakeRegionOCR()
        ocr.text = "Hello world"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(image: cleanImage),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            imageCopier: { data in copiedImages.withLock { $0.append(data) } }
        )
        controller.setCopyImage(true)
        controller.handleHotkey()

        try await waitUntil { popover.currentContent?.status == .translated }
        try await waitUntil { copiedImages.withLock { $0.count == 1 } }
        let ocrInput = try #require(ocr.lastImage)
        #expect(ScreenshotImageIO.pngData(ocrInput) == cleanPNG)
        let copiedPayload = try #require(copiedImages.withLock { $0.first })
        #expect(copiedPayload != cleanPNG)
    }

    @Test
    func ocrFailureLogsSafeDomainAndCodeWithoutText() async throws {
        let ocr = FakeRegionOCR()
        ocr.error = NSError(domain: "com.test.vision", code: 13)
        let popover = FakeSelectionPopover()
        let logger = RecordingLogger()
        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready }
        )

        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .failed }
        let failed = try #require(logger.records.first { $0.0 == "screenshot_ocr_failed" })
        #expect(failed.1["domain"] == "com.test.vision")
        #expect(failed.1["code"] == "13")
    }

    @Test
    func extractTextActionRunsCleanImageOCRAutoCopiesSkipsTranslationAndAllowsFollowUpTranslate() async throws {
        let copiedImages = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let copiedTexts = OSAllocatedUnfairLock<[String]>(initialState: [])
        let cleanImage = try #require(makeSolidTestImage(width: 120, height: 80))
        let cleanPNG = try #require(ScreenshotImageIO.pngData(cleanImage))
        let annotation = ScreenshotAnnotationItem(
            kind: .rectangle(rect: CGRect(x: 10, y: 10, width: 60, height: 40), lineWidth: 3),
            color: .red
        )
        let selector = FakeRegionSelector()
        selector.result = .completed(
            ScreenshotSelectionResult(
                rect: CGRect(x: 40, y: 80, width: 120, height: 80),
                annotations: [annotation],
                action: .extractText
            )
        )
        let ocr = FakeRegionOCR()
        ocr.text = "https://example.com/v1.2.3\n接口文档说明"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "https://example.com/v1.2.3\nAPI documentation"
        let logger = RecordingLogger()

        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(image: cleanImage),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: logger,
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            pasteboardWriter: { text in
                copiedTexts.withLock { $0.append(text) }
            },
            imageCopier: { data in
                copiedImages.withLock { $0.append(data) }
            }
        )
        controller.setCopyImage(true)
        controller.handleHotkey()

        try await waitUntil { popover.currentContent?.status == .extractedText }
        let ocrInput = try #require(ocr.lastImage)
        #expect(ScreenshotImageIO.pngData(ocrInput) == cleanPNG)
        #expect(copiedImages.withLock { $0.isEmpty })
        #expect(translator.texts.isEmpty)
        #expect(copiedTexts.withLock { $0 } == ["https://example.com/v1.2.3\n接口文档说明"])
        #expect(popover.currentContent?.displayTranslation == "https://example.com/v1.2.3\n接口文档说明")
        #expect(popover.currentContent?.clipboardHint == ScreenshotTranslateSupport.extractedTextCopiedHint)
        #expect(popover.currentContent?.showsTranslateAction == true)
        #expect(logger.records.contains { $0.0 == "screenshot_text_extracted" && $0.1["copied"] == "true" })

        popover.onTranslate?()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(translator.texts == ["https://example.com/v1.2.3\n接口文档说明"])
        #expect(popover.currentContent?.displayTranslation == "https://example.com/v1.2.3\nAPI documentation")
    }

    @Test
    func extractTextActionWithEmptyOCRShowsNoTextWithoutWritingClipboard() async throws {
        let copiedTexts = OSAllocatedUnfairLock<[String]>(initialState: [])
        let selector = FakeRegionSelector()
        selector.result = .completed(
            ScreenshotSelectionResult(
                rect: CGRect(x: 40, y: 80, width: 120, height: 80),
                annotations: [],
                action: .extractText
            )
        )
        let ocr = FakeRegionOCR()
        ocr.text = "   \n  "
        let popover = FakeSelectionPopover()

        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { StubSelectionTranslator() },
            backendReadiness: { .ready },
            pasteboardWriter: { text in
                copiedTexts.withLock { $0.append(text) }
            }
        )
        controller.handleHotkey()

        try await waitUntil { popover.currentContent?.status == .noTranslationNeeded }
        #expect(copiedTexts.withLock { $0.isEmpty })
        #expect(popover.currentContent?.displayTranslation == ScreenshotTranslateSupport.ocrEmptyCopy)
    }

    @Test
    func hotkeyFreezesDisplaysBeforeOverlayAndCropsFromFrozenSnapshotWithoutLiveRecapture() async throws {
        let fullFrozen = try #require(makeSolidTestImage(width: 800, height: 600))
        let snapshot = FrozenDisplaySnapshot(
            displayID: 77,
            screenFrame: CGRect(x: 0, y: 0, width: 400, height: 300),
            scale: 2,
            image: fullFrozen
        )
        let capturer = FakeRegionCapturer()
        capturer.frozenDisplays = [snapshot]

        let selector = FakeRegionSelector()
        selector.result = .completed(
            ScreenshotSelectionResult(
                rect: CGRect(x: 50, y: 60, width: 120, height: 90),
                annotations: [],
                action: .translate
            )
        )
        let freezeCountAtSelect = OSAllocatedUnfairLock<Int>(initialState: 0)
        selector.onSelect = {
            freezeCountAtSelect.withLock { $0 = capturer.freezeCallCount }
        }

        let ocr = FakeRegionOCR()
        ocr.text = "Chrome popup text"
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "浏览器弹窗文字"

        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: capturer,
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready }
        )
        controller.handleHotkey()

        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(freezeCountAtSelect.withLock { $0 } == 1)
        #expect(capturer.freezeCallCount == 1)
        #expect(selector.lastFrozenDisplaysCount == 1)
        #expect(capturer.rects.isEmpty)
        let cropped = try #require(ocr.lastImage)
        #expect(cropped.width == 240)
        #expect(cropped.height == 180)
    }
}

@MainActor
private final class StreamingStubSelectionTranslator: SelectionTranslating {
    private let partials: [String]
    private let finalResult: String

    init(partials: [String], finalResult: String) {
        self.partials = partials
        self.finalResult = finalResult
    }

    func translateSelection(_: String) async throws -> SelectionTranslationOutcome {
        SelectionTranslationOutcome(text: finalResult)
    }

    func translateSelectionStreaming(
        _: String,
        onPartial: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> SelectionTranslationOutcome {
        for partial in partials {
            onPartial(partial)
            await Task.yield()
        }
        return SelectionTranslationOutcome(text: finalResult)
    }

    func optimizePrompt(_ text: String, mode _: PromptOptimizeMode) async throws -> String {
        text
    }
}

extension ApplicationControllerTests {
    @Test
    func screenshotAutoCopyDefaultsOffAndTogglePersists() async throws {
        let store = RecordingConfigurationStore()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(!controller.configuration.autoCopyScreenshotTranslation)
        #expect(!controller.viewModel.autoCopyScreenshotTranslation)
        #expect(controller.configuration.screenshotTranslateHotkey == .screenshotTranslateDefault)
        controller.setAutoCopyScreenshotTranslation(true)
        try await controller.persistence.flush()
        #expect(controller.configuration.autoCopyScreenshotTranslation)
        #expect(await store.saved.last?.autoCopyScreenshotTranslation == true)
        let custom = KeyboardShortcutSpec(keyCode: KeyboardShortcutSpec.KeyCode.r, option: true)
        controller.setScreenshotTranslateHotkey(custom)
        try await controller.persistence.flush()
        #expect(controller.configuration.screenshotTranslateHotkey == custom)
        #expect(await store.saved.last?.screenshotTranslateHotkey == custom)
        await controller.stop()
    }
}

extension ScreenshotTranslateControllerTests {
    @Test
    func inPlaceImageTranslationReplacesBlocksAndSupportsManualActions() async throws {
        let ocr = StructuredStubRegionOCR(
            joinedText: "Open Settings\nhttps://example.com",
            blocks: [
                RegionOCRBlock(
                    text: "Open Settings",
                    boundingBox: CGRect(x: 0.1, y: 0.5, width: 0.5, height: 0.2),
                    lineCount: 1,
                    confidence: 0.96
                ),
                RegionOCRBlock(
                    text: "https://example.com",
                    boundingBox: CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.15),
                    lineCount: 1,
                    confidence: 0.96
                )
            ]
        )
        let presenter = RecordingTranslatedImagePresenter()
        let translator = BlockStubSelectionTranslator()
        let popover = FakeSelectionPopover()
        var copiedTexts: [String] = []
        let saver = ImageArtifactRecorder()

        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            pasteboardWriter: { copiedTexts.append($0) },
            imageSaver: { _, dir in
                saver.recordSave(dir)
                return dir.appendingPathComponent("in-place.png")
            },
            imageCopier: { _ in saver.recordCopy() },
            translatedImagePresenter: presenter
        )
        controller.handleHotkey()
        try await waitUntil { presenter.shownTranslatedCount == 1 }
        #expect(presenter.shownLoadingCount == 1)
        // Pure URL block must be skipped so only "Open Settings" goes to translation.
        #expect(translator.receivedBlocks == [["Open Settings"]])
        #expect(presenter.lastTranslatedText == "打开设置")
        #expect(popover.currentContent == nil)

        presenter.onCopyImage?()
        try await waitUntil { saver.copiedCount == 1 && presenter.lastCopyFeedback == .copied }
        presenter.onCopyText?()
        try await waitUntil { copiedTexts == ["打开设置"] }
        presenter.onSaveImage?()
        try await waitUntil { saver.saved.count == 1 && presenter.lastSavedPath != nil }
    }

    @Test
    func inPlaceImageTranslationFallsBackToPopoverWhenOCRReturnsNoBlocks() async throws {
        let ocr = FakeRegionOCR()
        ocr.text = "Hello world"
        let presenter = RecordingTranslatedImagePresenter()
        let popover = FakeSelectionPopover()
        let translator = StubSelectionTranslator()
        translator.result = "你好，世界"

        let controller = ScreenshotTranslateController(
            selector: FakeRegionSelector(),
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            translatedImagePresenter: presenter
        )
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .translated }
        #expect(presenter.shownTranslatedCount == 0)
        #expect(!presenter.isVisible)
        #expect(popover.currentContent?.displayTranslation == "你好，世界")
    }

    @Test
    func extractedTextPopoverSupportsStreamingOptimizeAndModeAutoRerun() async throws {
        let ocr = FakeRegionOCR()
        ocr.text = "帮我把这段上线通知润色得更专业"
        let popover = FakeSelectionPopover()
        let selector = FakeRegionSelector()
        selector.result = .completed(ScreenshotSelectionResult(
            rect: CGRect(x: 20, y: 40, width: 200, height: 80),
            annotations: [],
            action: .extractText
        ))
        let translator = StubSelectionTranslator()
        translator.optimizeResult = "各位好，我们计划于今日完成系统上线，届时请注意相关变更。"

        var observedModes: [PromptOptimizeMode] = []
        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(),
            ocr: ocr,
            popover: popover,
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: RecordingLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready }
        )
        controller.onOptimizeModeChange = { observedModes.append($0) }
        controller.handleHotkey()
        try await waitUntil { popover.currentContent?.status == .extractedText }
        #expect(popover.currentContent?.showsOptimizeAction == true)

        popover.simulateOptimize()
        try await waitUntil { popover.currentContent?.status == .optimized }
        #expect(translator.optimizedTexts == ["帮我把这段上线通知润色得更专业"])
        #expect(translator.optimizedModes == [.communicationPolish])
        #expect(popover.currentContent?.displayTranslation == translator.optimizeResult)

        popover.simulateOptimizeMode(.wordingFix)
        try await waitUntil { translator.optimizedModes.count == 2 && popover.currentContent?.status == .optimized }
        #expect(observedModes == [.wordingFix])
        #expect(translator.optimizedModes == [.communicationPolish, .wordingFix])
    }
}

private final class StructuredStubRegionOCR: RegionTextRecognizing, @unchecked Sendable {
    let joinedText: String
    let blocks: [RegionOCRBlock]

    init(joinedText: String, blocks: [RegionOCRBlock]) {
        self.joinedText = joinedText
        self.blocks = blocks
    }

    func recognizeJoinedText(image _: CGImage) async throws -> String {
        joinedText
    }

    func recognizeStructured(image _: CGImage) async throws -> RegionOCRResult {
        RegionOCRResult(joinedText: joinedText, blocks: blocks)
    }
}

@MainActor
private final class BlockStubSelectionTranslator: SelectionTranslating {
    private(set) var receivedBlocks: [[String]] = []

    func translateSelection(_ text: String) async throws -> SelectionTranslationOutcome {
        SelectionTranslationOutcome(text: text)
    }

    func translateBlocks(_ texts: [String], direction _: SelectionTranslationDirection) async throws -> [String] {
        receivedBlocks.append(texts)
        return texts.map { $0 == "Open Settings" ? "打开设置" : $0 }
    }

    func optimizePrompt(_ text: String, mode _: PromptOptimizeMode) async throws -> String {
        text
    }
}

@MainActor
private final class RecordingTranslatedImagePresenter: ScreenshotTranslatedImagePresenting {
    var supportsPresentation: Bool { true }
    private(set) var isVisible = false
    var onCopyImage: (() -> Void)?
    var onSaveImage: (() -> Void)?
    var onSaveImageAs: (() -> Void)?
    var onCopyText: (() -> Void)?
    var onRevealSavedImage: ((String) -> Void)?
    var onDismiss: (() -> Void)?

    private(set) var shownLoadingCount = 0
    private(set) var shownTranslatedCount = 0
    private(set) var lastTranslatedText: String?
    private(set) var lastSavedPath: String?
    private(set) var lastCopyFeedback: SelectionCopyFeedback?

    func showLoading(originalImage _: CGImage, screenFrame _: CGRect, statusText _: String) {
        shownLoadingCount += 1
        isVisible = true
    }

    func showTranslated(
        originalImage _: CGImage,
        translatedImage _: CGImage,
        originalText _: String,
        translatedText: String,
        screenFrame _: CGRect,
        savedImagePath: String?,
        statusHint _: String?
    ) {
        shownTranslatedCount += 1
        lastTranslatedText = translatedText
        lastSavedPath = savedImagePath
        isVisible = true
    }

    func updateSavedImagePath(_ path: String?) {
        lastSavedPath = path
    }

    func updateCopyFeedback(_ feedback: SelectionCopyFeedback, target _: ScreenshotTranslatedCopyTarget) {
        lastCopyFeedback = feedback
    }

    func dismiss() {
        isVisible = false
    }
}
