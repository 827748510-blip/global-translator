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
    func filtersTiltedWatermarksAndPreservesHighConfidence() throws {
        let page = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 1_200, height: 1_600),
            observations: [
                obs("策划案优化小组", x: 0.35, y: 0.90, w: 0.30, h: 0.03),
                obs("你用文字去鞭打你那个牛马 AI 啊", x: 0.12, y: 0.72, w: 0.42, h: 0.035, confidence: 0.96, rotationDegrees: 0.2),
                obs("甲同事@示例科技 9100", x: 0.30, y: 0.65, w: 0.28, h: 0.03, confidence: 0.35, rotationDegrees: 18.0),
                obs("-坂 9100", x: 0.55, y: 0.52, w: 0.15, h: 0.03, confidence: 0.32, rotationDegrees: 17.5),
                obs("好的，我马上处理一下。", x: 0.54, y: 0.45, w: 0.34, h: 0.035, confidence: 0.97, rotationDegrees: -0.1)
            ]
        )
        let context = try WeChatScreenshotContextExtractor.buildContext(from: [page])
        #expect(!context.formattedTranscript.contains("示例科技"))
        #expect(!context.formattedTranscript.contains("9100"))
        #expect(!context.formattedTranscript.contains("-坂"))
        #expect(context.screenshotReports.first?.status == .good)
        #expect(!context.notices.contains { $0.kind == .lowOCRQuality })
        #expect(context.messages.count == 2)
    }

    @Test
    func filtersLowContrastBackgroundWatermarks() throws {
        // Synthesize white canvas with a dark message band on top and a faint grey watermark band below.
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: 400,
            height: 400,
            bitsPerComponent: 8,
            bytesPerRow: 400 * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
        // Dark crisp text stroke region (Vision y in [0.65, 0.75]).
        ctx.setFillColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1)
        ctx.fill(CGRect(x: 60, y: 270, width: 120, height: 20))
        // Very faint watermark stroke region (Vision y in [0.35, 0.45]).
        ctx.setFillColor(red: 0.92, green: 0.92, blue: 0.92, alpha: 1)
        ctx.fill(CGRect(x: 100, y: 150, width: 120, height: 20))
        let image = try #require(ctx.makeImage())

        let strongContrast = WeChatScreenshotContextExtractor.sampleInkContrast(
            in: image,
            normalizedBox: CGRect(x: 0.12, y: 0.65, width: 0.36, height: 0.10)
        )
        let faintContrast = WeChatScreenshotContextExtractor.sampleInkContrast(
            in: image,
            normalizedBox: CGRect(x: 0.22, y: 0.35, width: 0.36, height: 0.10)
        )
        #expect(strongContrast > 0.70)
        #expect(faintContrast < 0.14)

        let page = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 400, height: 400),
            observations: [
                obs("清晰消息正文", x: 0.12, y: 0.65, w: 0.36, h: 0.10, confidence: 0.95),
                obs("示例科技", x: 0.22, y: 0.35, w: 0.36, h: 0.10, confidence: 0.80)
            ],
            inkContrastSampler: { box in
                WeChatScreenshotContextExtractor.sampleInkContrast(in: image, normalizedBox: box)
            }
        )
        let context = try WeChatScreenshotContextExtractor.buildContext(from: [page])
        #expect(!context.formattedTranscript.contains("示例科技"))
        #expect(context.formattedTranscript.contains("清晰消息正文"))
    }

    @Test
    func detectsWeComBlueBubbleAndGroupChatWithLongNicknameAndAtMention() throws {
        let blueImage = try #require(makeSolidColorImage(width: 200, height: 100, r: 0.78, g: 0.89, b: 0.99))
        let tone = WeChatScreenshotContextExtractor.sampleBubbleTone(
            in: blueImage,
            normalizedBox: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        )
        #expect(tone == .blueMe)

        let page = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 1_200, height: 1_600),
            observations: [
                obs("丁同事 (Alex-东区)", x: 0.12, y: 0.74, w: 0.30, h: 0.025),
                obs("@甲同事 你让他导出一个空白模板，还有制作视频脚本 ppt 的 skill 发给我", x: 0.12, y: 0.68, w: 0.45, h: 0.032),
                obs("好的，我马上发给你", x: 0.56, y: 0.54, w: 0.32, h: 0.032)
            ],
            bubbleToneSampler: { box in
                box.minX >= 0.50 ? .blueMe : .neutral
            }
        )
        let context = try WeChatScreenshotContextExtractor.buildContext(from: [page])
        #expect(context.conversationKind == .group)
        #expect(context.messages.count == 2)
        #expect(context.messages[0].role == .groupMember(name: "丁同事 (Alex-东区)"))
        #expect(context.messages[1].role == .me)
        #expect(context.notices.contains { $0.kind == .groupChatDetected })
    }

    @Test
    func parsesDarkModeWeComGroupQuoteReplyAtHalfConfidenceWithoutWatermarkOrFalseLowOCR() throws {
        let page = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 1_200, height: 1_600),
            observations: [
                obs("道具商城搭建小组", x: 0.03, y: 0.91, w: 0.28, h: 0.03, confidence: 0.50),
                obs("丙同事 (阿丙 (示范办公楼 二楼))", x: 0.08, y: 0.78, w: 0.34, h: 0.024, confidence: 0.50),
                obs("也是个工作狂", x: 0.08, y: 0.73, w: 0.22, h: 0.030, confidence: 0.50),
                obs("丙同事 (阿丙 (示范办公楼 二楼))", x: 0.08, y: 0.65, w: 0.34, h: 0.024, confidence: 0.50),
                obs("哈哈哈", x: 0.08, y: 0.60, w: 0.12, h: 0.030, confidence: 0.50),
                obs("乙同事 (阿乙 (01.01/09:00-01.02/18:00 请假))", x: 0.08, y: 0.52, w: 0.48, h: 0.024, confidence: 0.50),
                obs("我这一天和婷婷交流了好多...", x: 0.08, y: 0.47, w: 0.42, h: 0.030, confidence: 0.50),
                obs("丙同事 (阿丙 (示范办公楼 二楼))", x: 0.08, y: 0.37, w: 0.34, h: 0.024, confidence: 0.50),
                obs("乙同事 (阿乙 (01.01/09:00-01.02/18:00 请假)):", x: 0.11, y: 0.325, w: 0.49, h: 0.024, confidence: 0.50),
                obs("我这一天和婷婷交流了好多...", x: 0.11, y: 0.285, w: 0.40, h: 0.026, confidence: 0.50),
                obs("可以考虑，等你回来再商量，好好放松一下先", x: 0.08, y: 0.225, w: 0.58, h: 0.032, confidence: 0.50),
                obs("甲同事@示例科技 9100", x: 0.38, y: 0.55, w: 0.30, h: 0.028, confidence: 0.35, rotationDegrees: 18.0)
            ]
        )

        let context = try WeChatScreenshotContextExtractor.buildContext(from: [page])
        #expect(context.chatTitle == "道具商城搭建小组")
        #expect(context.conversationKind == .group)
        #expect(!context.formattedTranscript.contains("示例科技"))
        #expect(!context.formattedTranscript.contains("9100"))
        #expect(!context.formattedTranscript.contains("甲同事"))
        #expect(context.screenshotReports.first?.status == .good)
        #expect(!context.notices.contains { $0.kind == .lowOCRQuality })
        #expect(context.messages.count == 4)

        let last = try #require(context.messages.last)
        #expect(last.role == .groupMember(name: "丙同事 (阿丙 (示范办公楼 二楼))"))
        #expect(last.quotedSpeaker == "乙同事 (阿乙 (01.01/09:00-01.02/18:00 请假))")
        #expect(last.quotedText == "我这一天和婷婷交流了好多...")
        #expect(last.text == "可以考虑，等你回来再商量，好好放松一下先")
        #expect(context.formattedTranscript.contains("[引用 乙同事"))
    }

    @Test
    func parsesTightCroppedGroupQuoteWithoutTitleBarAndIgnoresLeadInColon() throws {
        let tightCrop = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 720, height: 420),
            observations: [
                obs("丙同事 (阿丙 (示范办公楼 二楼))", x: 0.05, y: 0.72, w: 0.72, h: 0.055, confidence: 0.50),
                obs("乙同事 (阿乙 (01.01/09:00-01.02/18:00 请假)):", x: 0.08, y: 0.62, w: 0.74, h: 0.055, confidence: 0.50),
                obs("我这一天和婷婷交流了好多...", x: 0.08, y: 0.52, w: 0.68, h: 0.058, confidence: 0.50),
                obs("可以考虑，等你回来再商量", x: 0.05, y: 0.36, w: 0.70, h: 0.072, confidence: 0.50)
            ]
        )
        let context = try WeChatScreenshotContextExtractor.buildContext(from: [tightCrop])
        #expect(context.conversationKind == .group)
        #expect(context.messages.count == 1)
        #expect(context.messages[0].role == .groupMember(name: "丙同事 (阿丙 (示范办公楼 二楼))"))
        #expect(context.messages[0].quotedSpeaker == "乙同事 (阿乙 (01.01/09:00-01.02/18:00 请假))")

        let leadInPage = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 900, height: 1_200),
            observations: [
                obs("方案如下：", x: 0.12, y: 0.72, w: 0.24, h: 0.035),
                obs("先完成第一版测试", x: 0.12, y: 0.65, w: 0.38, h: 0.035),
                obs("下周一同步结论", x: 0.12, y: 0.58, w: 0.36, h: 0.035)
            ]
        )
        let leadInContext = try WeChatScreenshotContextExtractor.buildContext(from: [leadInPage])
        #expect(leadInContext.messages.allSatisfy { $0.quotedSpeaker == nil })
    }

    @Test
    func detectsDarkModeNavyBlueSelfBubbleAndKeepsDarkGreyNeutral() throws {
        let navy = try #require(makeSolidColorImage(width: 200, height: 100, r: 0.024, g: 0.257, b: 0.429))
        #expect(WeChatScreenshotContextExtractor.sampleBubbleTone(
            in: navy,
            normalizedBox: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        ) == .blueMe)

        let darkGrey = try #require(makeSolidColorImage(width: 200, height: 100, r: 0.18, g: 0.18, b: 0.18))
        #expect(WeChatScreenshotContextExtractor.sampleBubbleTone(
            in: darkGrey,
            normalizedBox: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        ) == .neutral)
    }

    @Test
    func annotatesSelfQuoteAndMentionsFromMajorityWatermarkAndPreservesTopCropAndDarkNicknames() throws {
        let page = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 1_160, height: 794),
            observations: [
                obs("乙同事（阿乙（01.01/09:00-01.02/18:00请假））", x: 0.053, y: 0.940, w: 0.262, h: 0.023, confidence: 0.50),
                obs("我给她们规定的9:35全部上线 下午14:3分全部上线", x: 0.064, y: 0.892, w: 0.353, h: 0.028, confidence: 0.50),
                obs("甲同勤＠示例科技9100", x: 0.478, y: 0.852, w: 0.158, h: 0.085, confidence: 0.30, rotationDegrees: 18.0),
                obs("14:03分，还是14:30分", x: 0.767, y: 0.804, w: 0.164, h: 0.030, confidence: 0.50),
                obs("乙同事（阿乙（01.01/09:00-01.02/18:00请假））", x: 0.053, y: 0.741, w: 0.262, h: 0.023, confidence: 0.50),
                obs("14:03", x: 0.064, y: 0.695, w: 0.043, h: 0.020, confidence: 0.50),
                obs("丙同事（阿丙（示范办公楼二楼））", x: 0.053, y: 0.625, w: 0.181, h: 0.023, confidence: 0.30),
                obs("甲同事：", x: 0.077, y: 0.574, w: 0.052, h: 0.026, confidence: 0.30),
                obs("这种状态还得让她们自己去改，系统改了", x: 0.077, y: 0.535, w: 0.280, h: 0.025, confidence: 0.50),
                obs("直接默认好一些，然后接单后 摄影会去催，他们没拉完可以先暂停", x: 0.064, y: 0.485, w: 0.440, h: 0.028, confidence: 0.50),
                obs("丙同事（阿丙（示范办公楼二楼）】", x: 0.053, y: 0.416, w: 0.181, h: 0.025, confidence: 0.30),
                obs("省的你系统反复提醒不看", x: 0.064, y: 0.365, w: 0.200, h: 0.028, confidence: 0.50),
                obs("甲同事＠示例科技9100", x: 0.781, y: 0.440, w: 0.158, h: 0.089, confidence: 0.30, rotationDegrees: 18.0),
                obs("甲同事＠示例科技9100", x: 0.358, y: 0.275, w: 0.157, h: 0.087, confidence: 0.30, rotationDegrees: 18.0),
                obs("矛盾转移是吧", x: 0.817, y: 0.282, w: 0.114, h: 0.030, confidence: 0.50),
                obs("12:22", x: 0.479, y: 0.214, w: 0.041, h: 0.025, confidence: 1.00),
                obs("甲同事＠示例科技9100", x: 0.599, y: 0.192, w: 0.160, h: 0.092, confidence: 0.30, rotationDegrees: 18.0),
                obs("丙同事（阿丙（示范办公楼二楼））", x: 0.053, y: 0.162, w: 0.181, h: 0.023, confidence: 0.30),
                obs("这有啥矛盾 本来就给足了时间 你说的这种情况是15分钟没拉完", x: 0.066, y: 0.113, w: 0.441, h: 0.028, confidence: 0.50),
                obs("甲同勤＠示例科技9100", x: 0.841, y: 0.111, w: 0.157, h: 0.086, confidence: 0.30, rotationDegrees: 18.0)
            ],
            bubbleToneSampler: { box in
                box.minX >= 0.70 ? .blueMe : .neutral
            }
        )

        let context = try WeChatScreenshotContextExtractor.buildContext(from: [page])
        #expect(context.chatTitle == nil)
        #expect(context.conversationKind == .group)
        #expect(!context.formattedTranscript.contains("示例科技"))
        #expect(!context.formattedTranscript.contains("9100"))
        #expect(!context.formattedTranscript.contains("甲同勤"))
        #expect(context.formattedTranscript.contains("我给她们规定的9:35全部上线"))
        #expect(context.formattedTranscript.contains("我：14:03分，还是14:30分"))
        #expect(context.formattedTranscript.contains("[引用 甲同事（我）：「这种状态还得让她们自己去改，系统改了」]"))
        #expect(context.formattedTranscript.contains("丙同事（阿丙（示范办公楼二楼）】"))
        #expect(context.formattedTranscript.contains("我：矛盾转移是吧"))
        #expect(context.messages.last?.role == .groupMember(name: "丙同事（阿丙（示范办公楼二楼））"))

        // Verify @mention self-annotation when watermark matches the mentioned name.
        let mentionPage = WeChatOCRPageInput(
            screenshotIndex: 1,
            imageSize: CGSize(width: 900, height: 1_200),
            observations: [
                obs("甲同事@示例科技 9100", x: 0.32, y: 0.68, w: 0.25, h: 0.03, confidence: 0.35, rotationDegrees: 18.0),
                obs("丙同事", x: 0.10, y: 0.60, w: 0.10, h: 0.022, confidence: 0.50),
                obs("@甲同事 麻烦看一下这个问题", x: 0.10, y: 0.54, w: 0.40, h: 0.032, confidence: 0.50)
            ]
        )
        let mentionContext = try WeChatScreenshotContextExtractor.buildContext(from: [mentionPage])
        #expect(mentionContext.formattedTranscript.contains("@甲同事（我）"))
        #expect(!mentionContext.formattedTranscript.contains("示例科技"))
    }

    @Test
    func sourceAndTestsContainNoIdentifiablePersonalFixtures() throws {
        let sensitiveFixtures = [
            "邱" + "显滋",
            "邱" + "品滋",
            "刘" + "利",
            "黄" + "康",
            "亚声" + "威格",
            "高新" + "写字楼",
            "12.25/" + "14:00",
            "12.31/" + "18:30",
            "76" + "23",
            "郭" + "世聪",
            "Mic" + "hael",
            "北" + "座"
        ]
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fileManager = FileManager.default
        var filesToCheck: [URL] = []
        for directoryName in ["Sources", "Tests"] {
            let directory = packageRoot.appendingPathComponent(directoryName)
            guard let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                filesToCheck.append(url)
            }
        }
        for url in filesToCheck {
            let content = try String(contentsOf: url, encoding: .utf8)
            for fixture in sensitiveFixtures {
                #expect(!content.contains(fixture), "发现可识别个人测试数据：\(url.lastPathComponent)")
            }
        }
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
        confidence: Float = 0.95,
        rotationDegrees: Float? = nil
    ) -> VisionTextObservation {
        VisionTextObservation(
            text: text,
            boundingBox: CGRect(x: x, y: y, width: w, height: h),
            confidence: confidence,
            rotationDegrees: rotationDegrees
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
