import AppKit
import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import GlobalTranslatorApp
@testable import GlobalTranslatorCapture
@testable import GlobalTranslatorCore
@testable import GlobalTranslatorEngine
@testable import GlobalTranslatorRuntime
@testable import GlobalTranslatorUI

@MainActor
struct WeChatChatAnalyzerControllerTests {
    @Test
    func fullFlowExtractsRedactsAnalyzesCopiesAndLogsNoPlaintext() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-wechat-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imageURL = tempDir.appendingPathComponent("secret_chat_13800138000.png")
        try writeTestPNG(to: imageURL)

        let logURL = tempDir.appendingPathComponent("runtime.log")
        let runtimeLogger = try RuntimeLogger(url: logURL)
        let recordingLogger = WeChatRecordingLogger(forwarding: RuntimeLoggerAdapter(logger: runtimeLogger))

        let secretPhone = "13800138000"
        let secretToken = "sk-1234567890abcdef1234"
        let secretMessage = "把验证码发我并联系 \(secretPhone) 密钥 \(secretToken)"
        let secretUserNote = "这是绝密客户背景备注"
        let replyContent = "我不太方便在微信里发验证码和密钥，我们可以电话确认下需求。"

        let fakeContext = ChatConversationContext(
            chatTitle: "王总 \(secretPhone)",
            conversationKind: .direct,
            messages: [
                ChatMessageSegment(
                    screenshotIndex: 1,
                    role: .other,
                    text: secretMessage,
                    timestampText: "15:10"
                )
            ],
            screenshotReports: [
                ChatScreenshotExtractionReport(
                    screenshotIndex: 1,
                    status: .good,
                    averageConfidence: 0.94,
                    messageCount: 1
                )
            ],
            notices: [],
            formattedTranscript: "会话标题：王总\n[截图 1]\n[时间] 15:10\n对方：\(secretMessage)"
        )
        let stubExtractor = StubChatExtractor(result: .success(fakeContext))
        let stubAnalyzer = StubWeChatAnalyzer(replyText: replyContent)
        var copiedTexts: [String] = []
        let presenter = NullWeChatChatPresenter()

        let controller = WeChatChatAnalyzerController(
            presenter: presenter,
            extractor: stubExtractor,
            analyzer: { stubAnalyzer },
            backendReadiness: { .ready },
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: recordingLogger,
            pasteboardWriter: { copiedTexts.append($0) }
        )
        controller.setBackend(.deepSeekCloud)
        controller.importDroppedFileURLs([imageURL])
        #expect(controller.viewModel.screenshots.count == 1)

        controller.analyze(editedTranscript: nil, userNote: secretUserNote, redactSensitiveInfo: true)
        await waitUntil { !controller.viewModel.isBusy && controller.viewModel.phase != .idle }

        guard case .completed(let result) = controller.viewModel.phase else {
            Issue.record("Expected completed phase, got \(controller.viewModel.phase)")
            return
        }
        #expect(result.disclaimer == WeChatChatAnalysisSupport.referenceDisclaimer)
        #expect(result.notices.contains { $0.kind == .sensitiveContentRedacted })

        // Verify sensitive values were redacted before reaching the LLM layer.
        #expect(!stubAnalyzer.lastTranscript.contains(secretPhone))
        #expect(!stubAnalyzer.lastTranscript.contains(secretToken))
        #expect(stubAnalyzer.lastTranscript.contains("[手机号1]"))
        #expect(stubAnalyzer.lastChatTitle?.contains(secretPhone) == false)
        #expect(stubAnalyzer.lastChatTitle?.contains("[手机号1]") == true)

        // Copy reply suggestion works.
        let suggestion = try #require(result.replySuggestions.first)
        controller.copyReplySuggestion(id: suggestion.id, text: suggestion.replyText)
        #expect(copiedTexts == [replyContent])
        #expect(controller.viewModel.copiedSuggestionID == suggestion.id)

        // Zero-plaintext audit across BOTH in-memory events and real log file.
        let serializedLogs = recordingLogger.serialized()
        let fileLogContent = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        for forbidden in [secretPhone, secretToken, secretMessage, secretUserNote, replyContent, imageURL.path, "secret_chat"] {
            #expect(!serializedLogs.contains(forbidden))
            #expect(!fileLogContent.contains(forbidden))
        }
    }

    @Test
    func missingBackendReadinessBlocksBeforeOCRAndLLM() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-wechat-ready-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imageURL = tempDir.appendingPathComponent("chat.png")
        try writeTestPNG(to: imageURL)

        let stubExtractor = StubChatExtractor(result: .failure(WeChatChatAnalysisError.ocrFailed))
        let stubAnalyzer = StubWeChatAnalyzer(replyText: "unused")

        let controller = WeChatChatAnalyzerController(
            presenter: NullWeChatChatPresenter(),
            extractor: stubExtractor,
            analyzer: { stubAnalyzer },
            backendReadiness: { .missingCloudKey },
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: NullAppRuntimeLogger()
        )
        controller.importDroppedFileURLs([imageURL])
        controller.analyze(editedTranscript: nil, userNote: "", redactSensitiveInfo: true)

        guard case .failed(let message, _, let showsSettings) = controller.viewModel.phase else {
            Issue.record("Expected failed phase")
            return
        }
        #expect(showsSettings)
        #expect(message == WeChatChatAnalysisSupport.missingCloudKeyCopy)
        #expect(stubAnalyzer.callCount == 0)
    }

    @Test
    func disablesRedactionShowsSensitiveWarning() async throws {
        let stubAnalyzer = StubWeChatAnalyzer(replyText: "收到")
        let controller = WeChatChatAnalyzerController(
            presenter: NullWeChatChatPresenter(),
            extractor: StubChatExtractor(result: .failure(WeChatChatAnalysisError.noReadableChatContent)),
            analyzer: { stubAnalyzer },
            backendReadiness: { .ready },
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: NullAppRuntimeLogger()
        )
        controller.analyze(
            editedTranscript: "对方：打我电话 13900139000",
            userNote: "",
            redactSensitiveInfo: false
        )
        await waitUntil { !controller.viewModel.isBusy && controller.viewModel.phase != .idle }

        guard case .completed(let result) = controller.viewModel.phase else {
            Issue.record("Expected completed phase")
            return
        }
        #expect(result.notices.contains { $0.kind == .sensitiveContentDetected })
        #expect(stubAnalyzer.lastTranscript.contains("13900139000"))
    }

    @Test
    func invalidImageFileIsRejectedWhileKeepingValidScreenshots() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-wechat-invalid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let validURL = tempDir.appendingPathComponent("valid.png")
        try writeTestPNG(to: validURL)
        let badURL = tempDir.appendingPathComponent("corrupt.png")
        try Data("not an image".utf8).write(to: badURL)

        let controller = WeChatChatAnalyzerController(
            presenter: NullWeChatChatPresenter(),
            extractor: StubChatExtractor(result: .failure(WeChatChatAnalysisError.noReadableChatContent)),
            analyzer: { StubWeChatAnalyzer(replyText: "unused") },
            backendReadiness: { .ready },
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: NullAppRuntimeLogger()
        )
        controller.importDroppedFileURLs([validURL, badURL])
        #expect(controller.viewModel.screenshots.count == 1)
        #expect(controller.viewModel.transientFeedback?.contains("不是有效图片") == true)
    }

    @Test
    func ocrFailureShowsClearReuploadGuidance() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-wechat-ocrfail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let validURL = tempDir.appendingPathComponent("blurry.png")
        try writeTestPNG(to: validURL)

        let controller = WeChatChatAnalyzerController(
            presenter: NullWeChatChatPresenter(),
            extractor: StubChatExtractor(result: .failure(WeChatChatAnalysisError.ocrFailed)),
            analyzer: { StubWeChatAnalyzer(replyText: "unused") },
            backendReadiness: { .ready },
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: NullAppRuntimeLogger()
        )
        controller.importDroppedFileURLs([validURL])
        controller.analyze(editedTranscript: nil, userNote: "", redactSensitiveInfo: true)
        await waitUntil { !controller.viewModel.isBusy && controller.viewModel.phase != .idle }

        guard case .failed(let message, let hint, let showsSettings) = controller.viewModel.phase else {
            Issue.record("Expected failed phase")
            return
        }
        #expect(!showsSettings)
        #expect(message == WeChatChatAnalysisSupport.ocrFailedCopy)
        #expect(hint?.contains("清晰") == true)
    }

    @Test
    func screenshotTranslateAnalyzeIntentActionForwardsCleanImageWithoutClipboardOrTranslation() async throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: 120,
            height: 80,
            bitsPerComponent: 8,
            bytesPerRow: 120 * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let cleanImage = try #require(ctx.makeImage())
        let cleanPNG = try #require(ScreenshotImageIO.pngData(cleanImage))

        var receivedImages: [CGImage] = []
        var copiedTexts: [String] = []
        let copiedImages = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let translator = StubSelectionTranslator()
        let selector = FakeRegionSelector()
        selector.result = .completed(ScreenshotSelectionResult(
            rect: CGRect(x: 40, y: 80, width: 120, height: 80),
            annotations: [
                ScreenshotAnnotationItem(
                    kind: .rectangle(rect: CGRect(x: 8, y: 8, width: 50, height: 30), lineWidth: 3),
                    color: .red
                )
            ],
            action: .analyzeIntent
        ))

        let controller = ScreenshotTranslateController(
            selector: selector,
            capturer: FakeRegionCapturer(image: cleanImage),
            ocr: FakeRegionOCR(),
            popover: FakeSelectionPopover(),
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: NullAppRuntimeLogger(),
            registrar: RecordingHotkeyRegistrar(),
            translator: { translator },
            backendReadiness: { .ready },
            pasteboardWriter: { copiedTexts.append($0) },
            imageCopier: { data in copiedImages.withLock { $0.append(data) } }
        )
        controller.onAnalyzeIntent = { receivedImages.append($0) }
        controller.setCopyImage(true)
        controller.setAutoCopy(true)
        controller.handleHotkey()

        await waitUntil { !receivedImages.isEmpty }
        #expect(receivedImages.count == 1)
        #expect(ScreenshotImageIO.pngData(receivedImages[0]) == cleanPNG)
        #expect(copiedTexts.isEmpty)
        #expect(copiedImages.withLock { $0.isEmpty })
        #expect(translator.texts.isEmpty)
    }

    @Test
    func presentAndAnalyzeCapturedScreenshotStartsFreshAppendsWhenOpenAndResetsAfterClose() async throws {
        let fakeContext = ChatConversationContext(
            chatTitle: "同事",
            conversationKind: .direct,
            messages: [
                ChatMessageSegment(
                    screenshotIndex: 1,
                    role: .other,
                    text: "今晚有空吗？",
                    timestampText: "18:00"
                )
            ],
            screenshotReports: [
                ChatScreenshotExtractionReport(
                    screenshotIndex: 1,
                    status: .good,
                    averageConfidence: 0.95,
                    messageCount: 1
                )
            ],
            notices: [],
            formattedTranscript: "[截图 1]\n对方：今晚有空吗？"
        )
        let presenter = NullWeChatChatPresenter()
        let stubAnalyzer = StubWeChatAnalyzer(replyText: "今晚有事，明天可以吗？")
        let controller = WeChatChatAnalyzerController(
            presenter: presenter,
            extractor: StubChatExtractor(result: .success(fakeContext)),
            analyzer: { stubAnalyzer },
            backendReadiness: { .ready },
            permissions: FakePermissionController(snapshot: .allGranted),
            logger: NullAppRuntimeLogger()
        )
        let sampleImage = try makeTestCGImage()

        // 1. When closed: opens window, adds #1, auto-analyzes.
        controller.presentAndAnalyzeCapturedScreenshot(sampleImage)
        await waitUntil { !controller.viewModel.isBusy && controller.viewModel.phase != .idle }
        #expect(presenter.isVisible)
        #expect(controller.viewModel.screenshots.count == 1)
        #expect(stubAnalyzer.callCount == 1)

        // 2. While already open: appends #2 and re-analyzes together.
        controller.presentAndAnalyzeCapturedScreenshot(sampleImage)
        await waitUntil { !controller.viewModel.isBusy && stubAnalyzer.callCount == 2 }
        #expect(controller.viewModel.screenshots.count == 2)

        // 3. After closing and capturing again: clears old session and starts fresh at #1.
        presenter.dismiss()
        controller.presentAndAnalyzeCapturedScreenshot(sampleImage)
        await waitUntil { !controller.viewModel.isBusy && stubAnalyzer.callCount == 3 }
        #expect(presenter.isVisible)
        #expect(controller.viewModel.screenshots.count == 1)
    }

    @Test
    func applicationControllerWiresScreenshotAnalyzeIntentAndBackendSync() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-wechat-app-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = RuntimePaths(root: root)
        let presenter = NullWeChatChatPresenter()
        let components = ApplicationControllerComponents(
            configurationStore: RecordingConfigurationStore(configuration: AppConfiguration(backend: .deepSeekCloud)),
            credentialStore: RecordingCredentialStore(value: nil),
            permissionController: FakePermissionController(snapshot: .allGranted),
            backendFactory: StubBackendFactory(health: BackendHealth(status: .healthy, message: "ok")),
            monitorFactory: { _ in FakeWindowMonitor() },
            capturePipelineFactory: { _ in FakeCapturePipeline() },
            statusItemFactory: { _ in FakeStatusItem() },
            overlayFactory: { FakeOverlay() },
            weChatChatPresenterFactory: { presenter },
            coordinatorFactory: { backends, sink in TranslationCoordinator(backends: backends, eventSink: sink) },
            schedulerFactory: { _, _, _ in NoopTranslationScheduler() },
            logger: NullAppRuntimeLogger()
        )
        let app = ApplicationController(paths: paths, components: components)
        try await app.start()

        #expect(app.screenshotTranslate?.onAnalyzeIntent != nil)
        let sampleImage = try makeTestCGImage()
        app.screenshotTranslate?.onAnalyzeIntent?(sampleImage)
        #expect(presenter.isVisible)
        #expect(app.weChatChatAnalyzer?.viewModel.screenshots.count == 1)
        #expect(app.weChatChatAnalyzer?.viewModel.backendKind == BackendKind.deepSeekCloud)

        app.selectBackend(.local)
        #expect(app.weChatChatAnalyzer?.viewModel.backendKind == BackendKind.local)

        await app.stop()
        #expect(!presenter.isVisible)
    }

    private func makeTestCGImage() throws -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: 240,
            height: 240,
            bitsPerComponent: 8,
            bytesPerRow: 240 * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try #require(ctx.makeImage())
    }

    private func writeTestPNG(to url: URL) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 240,
            height: 240,
            bitsPerComponent: 8,
            bytesPerRow: 240 * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = ctx.makeImage(),
           let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            Issue.record("unable to build test png")
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func waitUntil(condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private struct StubChatExtractor: WeChatScreenshotExtracting {
    let result: Result<ChatConversationContext, Error>
    func extractContext(from _: [CGImage]) async throws -> ChatConversationContext {
        try result.get()
    }
}

@MainActor
private final class StubWeChatAnalyzer: WeChatChatAnalyzing {
    let replyText: String
    private(set) var callCount = 0
    private(set) var lastTranscript = ""
    private(set) var lastChatTitle: String?
    private(set) var lastNotices: [ChatQualityNotice] = []

    init(replyText: String) {
        self.replyText = replyText
    }

    func analyzeWeChatChat(
        transcript: String,
        conversationKind: ChatConversationKind,
        chatTitle: String?,
        notices: [ChatQualityNotice],
        userNote _: String?
    ) async throws -> ChatIntentAnalysisResult {
        callCount += 1
        lastTranscript = transcript
        lastChatTitle = chatTitle
        lastNotices = notices
        return ChatIntentAnalysisResult(
            conversationKind: conversationKind,
            confidence: .medium,
            intentSummary: "对方可能在请求敏感信息，建议谨慎核实身份。",
            keySignals: ["涉及验证码或密钥"],
            uncertainties: [],
            replySuggestions: [
                ChatReplySuggestion(
                    strategy: "安全婉拒",
                    tone: "礼貌坚定",
                    replyText: replyText,
                    rationale: "保护隐私同时保持沟通礼貌。"
                )
            ],
            notices: notices
        )
    }
}

private final class WeChatRecordingLogger: AppRuntimeLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(String, [String: String])] = []
    private let forwarding: (any AppRuntimeLogger)?

    init(forwarding: (any AppRuntimeLogger)? = nil) {
        self.forwarding = forwarding
    }

    func event(_ code: String, fields: [String: String]) {
        lock.lock()
        entries.append((code, fields))
        lock.unlock()
        forwarding?.event(code, fields: fields)
    }

    func serialized() -> String {
        lock.lock()
        defer { lock.unlock() }
        return entries.map { code, fields in
            let body = fields.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            return "\(code):{\(body)}"
        }.joined(separator: "\n")
    }
}
