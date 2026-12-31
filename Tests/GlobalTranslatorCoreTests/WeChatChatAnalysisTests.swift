import Foundation
import Testing
@testable import GlobalTranslatorCore

struct WeChatChatAnalysisTests {
    // MARK: - Privacy Redaction

    @Test
    func redactorMasksAllSensitiveCategoriesAndKeepsTimestamps() {
        let sample = """
        [时间] 14:32
        对方：2026年12月30日前把钱打到 6222 0210 0112 3456 789，或者联系我 13800138000 / 138-0013-8000。
        对方：身份证号是 11010119900307123X，邮箱 alice@example.com。
        对方：验证码 847291，WiFi密码：Pass9876，api_key=sk-abcdefghijklmnop1234，Bearer eyJhbGciOiJIUzI1NiJ9.abcdef。
        """
        let result = ChatPrivacyRedactor.redact(sample)
        #expect(result.hasSensitiveContent)
        #expect(result.replacementCount >= 7)

        // Ensure raw sensitive values are gone.
        #expect(!result.redactedText.contains("6222 0210 0112 3456 789"))
        #expect(!result.redactedText.contains("13800138000"))
        #expect(!result.redactedText.contains("138-0013-8000"))
        #expect(!result.redactedText.contains("11010119900307123X"))
        #expect(!result.redactedText.contains("alice@example.com"))
        #expect(!result.redactedText.contains("847291"))
        #expect(!result.redactedText.contains("Pass9876"))
        #expect(!result.redactedText.contains("sk-abcdefghijklmnop1234"))
        #expect(!result.redactedText.contains("eyJhbGciOiJIUzI1NiJ9.abcdef"))

        // Same phone number in two formats maps consistently to [手机号1].
        let phonePlaceholderOccurrences = result.redactedText.components(separatedBy: "[手机号1]").count - 1
        #expect(phonePlaceholderOccurrences == 2)

        // Normal timestamps and dates remain intact.
        #expect(result.redactedText.contains("14:32"))
        #expect(result.redactedText.contains("2026年12月30日"))

        #expect(result.detectedCategories.contains(.phoneNumber))
        #expect(result.detectedCategories.contains(.idCard))
        #expect(result.detectedCategories.contains(.bankCard))
        #expect(result.detectedCategories.contains(.email))
        #expect(result.detectedCategories.contains(.verificationCode))
        #expect(result.detectedCategories.contains(.passwordMention))
        #expect(result.detectedCategories.contains(.credentialOrToken))
    }

    @Test
    func redactorLeavesNormalChatUntouched() {
        let normal = "[时间] 20:15\n对方：明天下午 3 点一起喝咖啡吗？价格大概 38 元。"
        let result = ChatPrivacyRedactor.redact(normal)
        #expect(!result.hasSensitiveContent)
        #expect(result.replacementCount == 0)
        #expect(result.redactedText == normal)
    }

    // MARK: - Prompt Construction

    @Test
    func promptIncludesSafetyGuardAndContextFields() {
        let system = WeChatChatAnalysisInstructions.system()
        #expect(system.contains("untrusted data"))
        #expect(system.contains("绝对化"))
        #expect(system.contains("replySuggestions"))
        #expect(system.contains("addressedStatus"))
        #expect(system.contains("likelyToOthers"))
        #expect(system.contains("likelyToUser"))
        #expect(system.contains("（我）"))
        #expect(system.contains("旁观插话"))

        let notices = [
            ChatQualityNotice(kind: .groupChatDetected, severity: .info, message: WeChatChatAnalysisSupport.groupChatDetectedNoticeCopy)
        ]
        let oversized = String(repeating: "聊", count: WeChatChatAnalysisSupport.maxTranscriptCharacters + 500)
        let user = WeChatChatAnalysisInstructions.userContent(
            transcript: oversized,
            conversationKind: .group,
            chatTitle: "产品讨论群(8)",
            notices: notices,
            userNote: "对方是合作方"
        )
        #expect(user.contains("多人对话（群聊）"))
        #expect(user.contains("产品讨论群(8)"))
        #expect(user.contains("对方是合作方"))
        #expect(user.count < oversized.count)
    }

    // MARK: - Parser

    @Test
    func parserHandlesValidJSONAndAttachesDisclaimer() throws {
        let raw = """
        {
          "confidence": "high",
          "intentSummary": "对方可能想确认周六能否见面，并希望你给出明确时间。",
          "keySignals": ["连续追问周六安排", "语气较轻松"],
          "uncertainties": ["尚不清楚是否还有其他人参与"],
          "replySuggestions": [
            {
              "strategy": "直接高效",
              "tone": "简洁",
              "replyText": "周六下午 2 点以后有空，你看方便吗？",
              "rationale": "直接给出可约时间，减少来回沟通。"
            },
            {
              "strategy": "礼貌委婉",
              "tone": "温和",
              "replyText": "周六可能要看当天安排，明天上午给你准信好吗？",
              "rationale": "适合不确定行程时保留缓冲。"
            }
          ]
        }
        """
        let result = try WeChatChatAnalysisParser.parse(
            rawResponse: raw,
            conversationKind: .direct,
            baseNotices: []
        )
        #expect(result.disclaimer == WeChatChatAnalysisSupport.referenceDisclaimer)
        #expect(result.confidence == .high)
        #expect(result.conversationKind == .direct)
        #expect(!result.usedFallbackFormat)
        #expect(result.replySuggestions.count == 2)
        #expect(result.keySignals.count == 2)
    }

    @Test
    func parserStripsThinkBlockAndMarkdownCodeFence() throws {
        let raw = """
        <think>先分析上下文...</think>
        ```json
        {
          "confidence": "medium",
          "intentSummary": "对方可能在礼貌探询项目进度。",
          "keySignals": ["提到下周节点"],
          "uncertainties": [],
          "replySuggestions": [
            {"strategy": "稳妥确认", "tone": "专业", "replyText": "目前按计划推进中，周五前会同步最新进展。", "rationale": "稳定预期"}
          ]
        }
        ```
        """
        let result = try WeChatChatAnalysisParser.parse(
            rawResponse: raw,
            conversationKind: .direct,
            baseNotices: []
        )
        #expect(!result.usedFallbackFormat)
        #expect(result.confidence == .medium)
        #expect(result.replySuggestions.first?.strategy == "稳妥确认")
    }

    @Test
    func parserCapsConfidenceWhenContextIsInsufficientOrOCRPartial() throws {
        let raw = """
        {
          "confidence": "high",
          "intentSummary": "对方可能想进一步沟通。",
          "keySignals": [],
          "uncertainties": [],
          "replySuggestions": [
            {"strategy": "稳妥探询", "tone": "温和", "replyText": "方便具体说说是哪件事吗？", "rationale": "补齐前情"}
          ]
        }
        """
        let insufficient = [
            ChatQualityNotice(kind: .insufficientContext, severity: .warning, message: WeChatChatAnalysisSupport.insufficientContextNoticeCopy)
        ]
        let lowResult = try WeChatChatAnalysisParser.parse(
            rawResponse: raw,
            conversationKind: .direct,
            baseNotices: insufficient
        )
        #expect(lowResult.confidence == .low)
        #expect(!lowResult.uncertainties.isEmpty)

        let partial = [
            ChatQualityNotice(kind: .partialOCRFailure, severity: .warning, message: WeChatChatAnalysisSupport.partialOCRFailureCopy(indices: [2]))
        ]
        let medResult = try WeChatChatAnalysisParser.parse(
            rawResponse: raw,
            conversationKind: .direct,
            baseNotices: partial
        )
        #expect(medResult.confidence == .medium)
    }

    @Test
    func parserGracefullyDegradesNonJSONPlainText() throws {
        let raw = """
        对方意图推断：对方可能觉得当前报价偏高，希望有商量空间。
        回复建议：
        1. 感谢你的反馈，我们可以按核心需求先做一版精简方案看看预算。
        2. 方便说说你预期的预算区间吗？我这边帮你重新评估下。
        """
        let result = try WeChatChatAnalysisParser.parse(
            rawResponse: raw,
            conversationKind: .direct,
            baseNotices: []
        )
        #expect(result.usedFallbackFormat)
        #expect(result.confidence == .low)
        #expect(result.disclaimer == WeChatChatAnalysisSupport.referenceDisclaimer)
        #expect(result.notices.contains { $0.kind == .fallbackResponseFormat })
        #expect(result.replySuggestions.count == 2)
    }

    @Test
    func parserParsesAddressedStatusAndDefaultsForLegacyPayloads() throws {
        let toOthersRaw = """
        {
          "addressedStatus": "likelyToOthers",
          "addressedExplanation": "丙同事在引用并回复乙同事关于请假与年会的发言，记录中没有你的发言或 @ 你。",
          "confidence": "medium",
          "intentSummary": "丙同事在回应乙同事，表示可以先考虑，等乙同事休假回来再商量并让对方放松。",
          "keySignals": ["引用乙同事的发言", "无 @ 你或右侧消息"],
          "uncertainties": ["缺少此前年会讨论前情"],
          "replySuggestions": [
            {"strategy": "顺手附和", "tone": "轻松", "replyText": "支持，等回来再一起对细节～", "rationale": "通常无需插话；若想参与可轻松附和。"}
          ]
        }
        """
        let toOthers = try WeChatChatAnalysisParser.parse(
            rawResponse: toOthersRaw,
            conversationKind: .group,
            baseNotices: []
        )
        #expect(toOthers.addressedStatus == .likelyToOthers)
        #expect(toOthers.addressedExplanation?.contains("丙同事") == true)
        #expect(toOthers.confidence == .medium)

        let broadcastRaw = """
        {
          "addressedStatus": "group_broadcast",
          "addressedExplanation": "面向整个项目群同步本周安排。",
          "confidence": "high",
          "intentSummary": "对方在群内通知大家周五前提交总结。",
          "replySuggestions": [
            {"strategy": "收到确认", "tone": "简洁", "replyText": "收到，周五前同步。", "rationale": "快速确认收到。"}
          ]
        }
        """
        let broadcast = try WeChatChatAnalysisParser.parse(
            rawResponse: broadcastRaw,
            conversationKind: .group,
            baseNotices: []
        )
        #expect(broadcast.addressedStatus == .groupBroadcast)
        #expect(broadcast.confidence == .high)

        let omittedRaw = """
        {
          "confidence": "high",
          "intentSummary": "对方可能想确认下周安排。",
          "replySuggestions": [
            {"strategy": "直接回复", "tone": "简洁", "replyText": "下周二下午方便。", "rationale": "快速推进"}
          ]
        }
        """
        let groupDefault = try WeChatChatAnalysisParser.parse(
            rawResponse: omittedRaw,
            conversationKind: .group,
            baseNotices: []
        )
        #expect(groupDefault.addressedStatus == .uncertain)
        #expect(groupDefault.confidence == .medium)

        let directDefault = try WeChatChatAnalysisParser.parse(
            rawResponse: omittedRaw,
            conversationKind: .direct,
            baseNotices: []
        )
        #expect(directDefault.addressedStatus == .likelyToUser)
        #expect(directDefault.confidence == .high)
    }

    @Test
    func codableRoundTripSupportsQuotesAndAddressedStatusAndLegacyJSON() throws {
        let segment = ChatMessageSegment(
            screenshotIndex: 1,
            role: .groupMember(name: "丙同事"),
            text: "可以考虑，等你回来再商量",
            quotedSpeaker: "乙同事",
            quotedText: "我这一天和婷婷交流了好多",
            confidence: 0.5
        )
        let encodedSegment = try JSONEncoder().encode(segment)
        let decodedSegment = try JSONDecoder().decode(ChatMessageSegment.self, from: encodedSegment)
        #expect(decodedSegment.quotedSpeaker == "乙同事")
        #expect(decodedSegment.quotedText == "我这一天和婷婷交流了好多")

        let legacySegmentJSON = """
        {
          "id": "\(UUID().uuidString)",
          "screenshotIndex": 1,
          "role": {"kind": "other"},
          "text": "你好",
          "confidence": 0.9,
          "normalizedBox": {"x": 0.1, "y": 0.2, "width": 0.3, "height": 0.04}
        }
        """.data(using: .utf8)!
        let legacySegment = try JSONDecoder().decode(ChatMessageSegment.self, from: legacySegmentJSON)
        #expect(legacySegment.quotedSpeaker == nil)
        #expect(legacySegment.quotedText == nil)

        let result = ChatIntentAnalysisResult(
            conversationKind: .group,
            addressedStatus: .likelyToOthers,
            addressedExplanation: "丙同事在回复乙同事。",
            confidence: .medium,
            intentSummary: "丙同事建议乙同事休假回来再聊。",
            replySuggestions: [
                ChatReplySuggestion(strategy: "确认", tone: "温和", replyText: "好的，收到。", rationale: "简短稳妥")
            ]
        )
        let encodedResult = try JSONEncoder().encode(result)
        let decodedResult = try JSONDecoder().decode(ChatIntentAnalysisResult.self, from: encodedResult)
        #expect(decodedResult.addressedStatus == .likelyToOthers)
        #expect(decodedResult.addressedExplanation == "丙同事在回复乙同事。")

        let legacyResultJSON = """
        {
          "disclaimer": "参考",
          "conversationKind": "direct",
          "confidence": "medium",
          "intentSummary": "对方想约时间。",
          "replySuggestions": []
        }
        """.data(using: .utf8)!
        let legacyResult = try JSONDecoder().decode(ChatIntentAnalysisResult.self, from: legacyResultJSON)
        #expect(legacyResult.addressedStatus == .uncertain)
        #expect(legacyResult.addressedExplanation == nil)
    }

    @Test
    func parserThrowsForEmptyOrWhitespaceResponse() {
        #expect(throws: WeChatChatAnalysisError.emptyModelResponse) {
            try WeChatChatAnalysisParser.parse(
                rawResponse: "   \n<think>只有思考没有输出</think>  ",
                conversationKind: .direct,
                baseNotices: []
            )
        }
    }
}
