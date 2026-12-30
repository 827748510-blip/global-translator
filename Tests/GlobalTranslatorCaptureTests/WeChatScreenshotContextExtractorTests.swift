import CoreGraphics
import Foundation
import Testing
@testable import GlobalTranslatorCapture

struct WeChatScreenshotContextExtractorTests {
    @Test
    func extractsDirectChatOrderRolesTimestampsAndFiltersChrome() throws {
        let page = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 900, height: 1_950),
            observations: [
                obs("9:41", x: 0.08, y: 0.96, w: 0.12, h: 0.025),
                obs("小王", x: 0.42, y: 0.90, w: 0.16, h: 0.03),
                obs("14:32", x: 0.44, y: 0.78, w: 0.12, h: 0.024),
                obs("这周六下午有空吗？", x: 0.12, y: 0.70, w: 0.40, h: 0.035),
                obs("应该可以，怎么啦？", x: 0.50, y: 0.60, w: 0.38, h: 0.035),
                obs("按住 说话", x: 0.35, y: 0.05, w: 0.30, h: 0.03)
            ]
        )

        let context = try WeChatScreenshotContextExtractor.buildContext(from: [page])
        #expect(context.chatTitle == "小王")
        #expect(context.conversationKind == .direct)
        #expect(context.messages.count == 2)
        #expect(context.messages[0].role == .other)
        #expect(context.messages[0].timestampText == "14:32")
        #expect(context.messages[0].text == "这周六下午有空吗？")
        #expect(context.messages[1].role == .me)
        #expect(context.formattedTranscript.contains("对方：这周六下午有空吗？"))
        #expect(context.formattedTranscript.contains("我：应该可以，怎么啦？"))
        #expect(!context.formattedTranscript.contains("按住 说话"))
        #expect(!context.formattedTranscript.contains("9:41"))
    }

    @Test
    func detectsGreenMeBubbleColorOnSynthesizedImage() throws {
        let image = try #require(makeSolidColorImage(width: 200, height: 100, r: 0.58, g: 0.93, b: 0.41))
        let tone = WeChatScreenshotContextExtractor.sampleBubbleTone(
            in: image,
            normalizedBox: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        )
        #expect(tone == .greenMe)

        let neutral = try #require(makeSolidColorImage(width: 200, height: 100, r: 0.95, g: 0.95, b: 0.95))
        let neutralTone = WeChatScreenshotContextExtractor.sampleBubbleTone(
            in: neutral,
            normalizedBox: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        )
        #expect(neutralTone == .neutral)
    }

    @Test
    func mergesOverlappingMultiScreenshotMessagesInChronologicalOrder() throws {
        let page1 = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 900, height: 1_900),
            observations: [
                obs("方案初稿我发你邮箱了", x: 0.12, y: 0.72, w: 0.42, h: 0.035),
                obs("收到，我现在看一下", x: 0.48, y: 0.62, w: 0.38, h: 0.035)
            ]
        )
        let page2 = WeChatOCRPageInput(
            screenshotIndex: 2,
            imageSize: CGSize(width: 900, height: 1_900),
            observations: [
                obs("收到，我现在看一下", x: 0.48, y: 0.78, w: 0.38, h: 0.035),
                obs("麻烦重点看第三页的排期", x: 0.12, y: 0.68, w: 0.46, h: 0.035)
            ]
        )

        let context = try WeChatScreenshotContextExtractor.buildContext(from: [page1, page2])
        #expect(context.overlapDeduplicatedCount == 1)
        #expect(context.messages.count == 3)
        #expect(context.notices.contains { $0.kind == .screenshotOverlapMerged })
    }

    @Test
    func detectsGroupChatWithNicknamesAndNotice() throws {
        let page = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 900, height: 1_900),
            observations: [
                obs("项目同步群(6)", x: 0.36, y: 0.90, w: 0.28, h: 0.03),
                obs("张三", x: 0.12, y: 0.74, w: 0.12, h: 0.022),
                obs("明天上午十点对一下需求", x: 0.12, y: 0.68, w: 0.45, h: 0.035),
                obs("李四", x: 0.12, y: 0.60, w: 0.12, h: 0.022),
                obs("好的，我把文档先整理出来", x: 0.12, y: 0.54, w: 0.46, h: 0.035)
            ]
        )

        let context = try WeChatScreenshotContextExtractor.buildContext(from: [page])
        #expect(context.conversationKind == .group)
        #expect(context.messages.count == 2)
        #expect(context.messages[0].role == .groupMember(name: "张三"))
        #expect(context.messages[1].role == .groupMember(name: "李四"))
        #expect(context.notices.contains { $0.kind == .groupChatDetected })
    }

    @Test
    func detectsNonTextVoiceAndStickerMarkers() throws {
        let page = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 900, height: 1_900),
            observations: [
                obs("等一下跟你说件事", x: 0.12, y: 0.74, w: 0.38, h: 0.035),
                obs("12\"", x: 0.12, y: 0.64, w: 0.10, h: 0.035),
                obs("[动画表情]", x: 0.12, y: 0.54, w: 0.22, h: 0.035)
            ]
        )

        let context = try WeChatScreenshotContextExtractor.buildContext(from: [page])
        #expect(context.notices.contains { $0.kind == .missingNonTextContent })
        #expect(context.formattedTranscript.contains("语音消息 12\""))
        #expect(context.formattedTranscript.contains("表情包"))
    }

    @Test
    func marksLowConfidenceBlurryScreenshot() throws {
        let page = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 900, height: 1_900),
            observations: [
                obs("模糊消息一二三四五六", x: 0.12, y: 0.70, w: 0.44, h: 0.035, confidence: 0.35),
                obs("收到", x: 0.62, y: 0.60, w: 0.18, h: 0.035, confidence: 0.40)
            ]
        )
        let context = try WeChatScreenshotContextExtractor.buildContext(from: [page])
        #expect(context.screenshotReports.first?.status == .lowConfidence)
        #expect(context.notices.contains { $0.kind == .lowOCRQuality })
    }

    @Test
    func handlesPartialOCRFailureAndInsufficientContext() throws {
        let validPage = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 900, height: 1_900),
            observations: [
                obs("嗯", x: 0.12, y: 0.70, w: 0.08, h: 0.035)
            ]
        )
        let failedPage = WeChatOCRPageInput(
            screenshotIndex: 2,
            imageSize: CGSize(width: 900, height: 1_900),
            observations: [],
            ocrFailed: true
        )
        let context = try WeChatScreenshotContextExtractor.buildContext(from: [validPage, failedPage])
        #expect(context.notices.contains { $0.kind == .partialOCRFailure && $0.message.contains("第 2 张") })
        #expect(context.notices.contains { $0.kind == .insufficientContext })
    }

    @Test
    func throwsWhenAllScreenshotsFailOrHaveNoText() async {
        let failingExtractor = WeChatScreenshotContextExtractor(recognizer: ThrowingOCRRecognizer())
        guard let image = makeSolidColorImage(width: 240, height: 480, r: 1, g: 1, b: 1) else {
            Issue.record("failed to create test image")
            return
        }
        await #expect(throws: WeChatChatAnalysisError.ocrFailed) {
            try await failingExtractor.extractContext(from: [image])
        }

        let emptyExtractor = WeChatScreenshotContextExtractor(recognizer: EmptyOCRRecognizer())
        await #expect(throws: WeChatChatAnalysisError.noReadableChatContent) {
            try await emptyExtractor.extractContext(from: [image])
        }
    }

    private func obs(
        _ text: String,
        x: CGFloat,
        y: CGFloat,
        w: CGFloat,
        h: CGFloat,
        confidence: Float = 0.95
    ) -> VisionTextObservation {
        VisionTextObservation(
            text: text,
            boundingBox: CGRect(x: x, y: y, width: w, height: h),
            confidence: confidence
        )
    }

    private func makeSolidColorImage(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}

private struct ThrowingOCRRecognizer: VisionTextRecognizing {
    enum StubError: Error { case boom }
    func recognize(image _: CGImage, level _: OCRRecognitionLevel) async throws -> [VisionTextObservation] {
        throw StubError.boom
    }
}

private struct EmptyOCRRecognizer: VisionTextRecognizing {
    func recognize(image _: CGImage, level _: OCRRecognitionLevel) async throws -> [VisionTextObservation] {
        []
    }
}
