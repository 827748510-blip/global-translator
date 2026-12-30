import CoreGraphics
import Foundation

public enum WeChatChatAnalysisSupport {
    public static let maxScreenshots = 8
    public static let maxImageFileBytes = 25 * 1_024 * 1_024
    public static let maxTranscriptCharacters = 6_000
    public static let maxUserNoteCharacters = 300

    public static let referenceDisclaimer =
        "以下意图推断与回复建议仅供沟通参考，不代表对方真实想法的绝对结论；请结合双方关系与实际语境酌情调整后再发送。"

    public static let ocrFailedCopy = "未能从截图中识别出文字，请重新上传更清晰的微信聊天截图。"
    public static let noReadableChatContentCopy = "未识别到可用的聊天记录文字，请确认截图包含聊天气泡并尽量保持画面清晰。"
    public static let tooManyScreenshotsCopy = "单次最多支持添加 8 张微信聊天截图，已自动跳过超出部分。"
    public static let invalidImageFileCopy = "部分文件不是有效图片或已损坏，已跳过。"
    public static let imageTooLargeCopy = "单张截图不能超过 25 MB，已跳过过大文件。"
    public static let missingCloudKeyCopy = "请先到设置填写 DeepSeek API Key 并测试连接。"
    public static let localBackendNotReadyCopy = "本地模型尚未就绪，请先到设置启动 Ollama 并测试连接。"
    public static let serviceUnavailableCopy = "当前分析服务暂不可用，请检查后端连接后重试。"
    public static let emptyModelResponseCopy = "模型返回内容为空或无法整理，请重试或补充更多聊天上下文。"
    public static let missingScreenCaptureCopy = "框选截屏需要屏幕录制权限，请先到设置授权。"
    public static let protectedCaptureCopy = "当前处于锁屏或安全输入状态，已暂停截屏采集。"
    public static let lowOCRQualityNoticeCopy = "部分截图清晰度或识别置信度偏低，建议对照下方文字核对，或重新上传更清晰的截图。"
    public static let insufficientContextNoticeCopy = "当前聊天上下文较有限（如消息过少、仅有单方发言或缺少前情），意图推断确定性较低，建议补充更早的截图。"
    public static let groupChatDetectedNoticeCopy = "检测到多人对话（群聊），请留意每条消息对应的发言人与指向对象；如不确定在跟谁说话，可先稳妥确认。"
    public static let missingNonTextContentNoticeCopy = "记录中包含未转文字的语音、表情包、图片或卡片消息，这些内容可能影响语气判断；如有需要可在下方手动补充说明。"
    public static let sensitiveContentDetectedNoticeCopy = "检测到记录中可能含有手机号、证件号、验证码或密码等敏感信息；当前未开启自动隐藏，请确认是否继续发送。"
    public static let fallbackFormatNoticeCopy = "模型未严格按预设卡片格式返回，已为您降级整理为可读结果，建议结合原文核对。"
    public static let localPrivacyBoundaryCopy = "本地模型：原图与文字全程留在你的电脑内，不上传至任何外部服务。"
    public static let cloudPrivacyBoundaryCopy = "DeepSeek 云端：原图仅在本机识别，绝不上传截图；仅发送聊天文字（默认自动隐藏敏感信息）。"

    public static func partialOCRFailureCopy(indices: [Int]) -> String {
        let joined = indices.map { "第 \($0) 张" }.joined(separator: "、")
        return "\(joined)截图未能识别出清晰文字，已基于其余截图继续分析，结果可能不够完整。"
    }

    public static func overlapMergedCopy(count: Int) -> String {
        "已自动合并相邻截图中重复的 \(count) 条消息，避免重复计入上下文。"
    }

    public static func sensitiveContentRedactedCopy(count: Int, categories: [ChatSensitiveCategory]) -> String {
        let labels = categories.map(\.displayTitle).joined(separator: "、")
        if labels.isEmpty {
            return "已在发送前自动隐藏 \(count) 处敏感信息，未发送原文。"
        }
        return "已在发送前自动隐藏 \(count) 处敏感信息（\(labels)），未发送原文。"
    }

    public static func cappedTranscript(_ text: String) -> String {
        guard text.count > maxTranscriptCharacters else { return text }
        return String(text.prefix(maxTranscriptCharacters))
    }

    public static func cappedUserNote(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxUserNoteCharacters else { return trimmed }
        return String(trimmed.prefix(maxUserNoteCharacters))
    }
}

public enum ChatConversationKind: String, Codable, Equatable, Sendable {
    case direct
    case group
    case unknown

    public var displayTitle: String {
        switch self {
        case .direct:
            return "一对一私聊"
        case .group:
            return "多人对话（群聊）"
        case .unknown:
            return "对话类型待确认"
        }
    }
}

public enum ChatAddresseeStatus: String, Codable, Equatable, Sendable {
    case likelyToUser
    case likelyToOthers
    case groupBroadcast
    case uncertain

    public var displayTitle: String {
        switch self {
        case .likelyToUser:
            return "大概率在对你说"
        case .likelyToOthers:
            return "可能不是在对你说"
        case .groupBroadcast:
            return "群内面向大家"
        case .uncertain:
            return "暂不确定是否在对你说"
        }
    }
}

public enum ChatMessageRole: Codable, Equatable, Sendable, Hashable {
    case other
    case me
    case groupMember(name: String)
    case system
    case unknown

    public var displayLabel: String {
        switch self {
        case .other:
            return "对方"
        case .me:
            return "我"
        case .groupMember(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "群成员" : trimmed
        case .system:
            return "系统/时间"
        case .unknown:
            return "待确认"
        }
    }

    public var isCounterparty: Bool {
        switch self {
        case .other, .groupMember:
            return true
        case .me, .system, .unknown:
            return false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case name
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "other":
            self = .other
        case "me":
            self = .me
        case "groupMember":
            let name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
            self = .groupMember(name: name)
        case "system":
            self = .system
        default:
            self = .unknown
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .other:
            try container.encode("other", forKey: .kind)
        case .me:
            try container.encode("me", forKey: .kind)
        case .groupMember(let name):
            try container.encode("groupMember", forKey: .kind)
            try container.encode(name, forKey: .name)
        case .system:
            try container.encode("system", forKey: .kind)
        case .unknown:
            try container.encode("unknown", forKey: .kind)
        }
    }
}

public enum ChatNonTextMarker: Codable, Equatable, Sendable, Hashable {
    case sticker
    case voiceWithoutTranscript(durationText: String?)
    case image
    case video
    case transfer
    case redPacket
    case file
    case link
    case call
    case recalled

    public var transcriptNotation: String {
        switch self {
        case .sticker:
            return "[表情包（含义未明）]"
        case .voiceWithoutTranscript(let durationText):
            if let durationText, !durationText.isEmpty {
                return "[语音消息 \(durationText)（未转文字，内容未知）]"
            }
            return "[语音消息（未转文字，内容未知）]"
        case .image:
            return "[图片消息（内容未识别）]"
        case .video:
            return "[视频消息（内容未识别）]"
        case .transfer:
            return "[转账卡片]"
        case .redPacket:
            return "[红包卡片]"
        case .file:
            return "[文件消息]"
        case .link:
            return "[链接/卡片消息]"
        case .call:
            return "[语音或视频通话记录]"
        case .recalled:
            return "[撤回提示]"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case durationText
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "sticker": self = .sticker
        case "voiceWithoutTranscript":
            let duration = try container.decodeIfPresent(String.self, forKey: .durationText)
            self = .voiceWithoutTranscript(durationText: duration)
        case "image": self = .image
        case "video": self = .video
        case "transfer": self = .transfer
        case "redPacket": self = .redPacket
        case "file": self = .file
        case "link": self = .link
        case "call": self = .call
        case "recalled": self = .recalled
        default: self = .sticker
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .sticker:
            try container.encode("sticker", forKey: .kind)
        case .voiceWithoutTranscript(let durationText):
            try container.encode("voiceWithoutTranscript", forKey: .kind)
            try container.encodeIfPresent(durationText, forKey: .durationText)
        case .image:
            try container.encode("image", forKey: .kind)
        case .video:
            try container.encode("video", forKey: .kind)
        case .transfer:
            try container.encode("transfer", forKey: .kind)
        case .redPacket:
            try container.encode("redPacket", forKey: .kind)
        case .file:
            try container.encode("file", forKey: .kind)
        case .link:
            try container.encode("link", forKey: .kind)
        case .call:
            try container.encode("call", forKey: .kind)
        case .recalled:
            try container.encode("recalled", forKey: .kind)
        }
    }
}

public struct ChatMessageSegment: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let screenshotIndex: Int
    public let role: ChatMessageRole
    public let text: String
    public let timestampText: String?
    public let quotedSpeaker: String?
    public let quotedText: String?
    public let nonTextMarkers: [ChatNonTextMarker]
    public let confidence: Float
    public let normalizedBox: CGRect

    public init(
        id: UUID = UUID(),
        screenshotIndex: Int,
        role: ChatMessageRole,
        text: String,
        timestampText: String? = nil,
        quotedSpeaker: String? = nil,
        quotedText: String? = nil,
        nonTextMarkers: [ChatNonTextMarker] = [],
        confidence: Float = 1.0,
        normalizedBox: CGRect = .zero
    ) {
        self.id = id
        self.screenshotIndex = screenshotIndex
        self.role = role
        self.text = text
        self.timestampText = timestampText
        self.quotedSpeaker = quotedSpeaker
        self.quotedText = quotedText
        self.nonTextMarkers = nonTextMarkers
        self.confidence = confidence
        self.normalizedBox = normalizedBox
    }

    private enum CodingKeys: String, CodingKey {
        case id, screenshotIndex, role, text, timestampText, quotedSpeaker, quotedText, nonTextMarkers, confidence, normalizedBox
    }

    private enum FrameKeys: String, CodingKey {
        case x, y, width, height
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        screenshotIndex = try container.decode(Int.self, forKey: .screenshotIndex)
        role = try container.decode(ChatMessageRole.self, forKey: .role)
        text = try container.decode(String.self, forKey: .text)
        timestampText = try container.decodeIfPresent(String.self, forKey: .timestampText)
        quotedSpeaker = try container.decodeIfPresent(String.self, forKey: .quotedSpeaker)
        quotedText = try container.decodeIfPresent(String.self, forKey: .quotedText)
        nonTextMarkers = try container.decodeIfPresent([ChatNonTextMarker].self, forKey: .nonTextMarkers) ?? []
        confidence = try container.decode(Float.self, forKey: .confidence)
        let frame = try container.nestedContainer(keyedBy: FrameKeys.self, forKey: .normalizedBox)
        normalizedBox = CGRect(
            x: try frame.decode(CGFloat.self, forKey: .x),
            y: try frame.decode(CGFloat.self, forKey: .y),
            width: try frame.decode(CGFloat.self, forKey: .width),
            height: try frame.decode(CGFloat.self, forKey: .height)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(screenshotIndex, forKey: .screenshotIndex)
        try container.encode(role, forKey: .role)
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(timestampText, forKey: .timestampText)
        try container.encodeIfPresent(quotedSpeaker, forKey: .quotedSpeaker)
        try container.encodeIfPresent(quotedText, forKey: .quotedText)
        try container.encode(nonTextMarkers, forKey: .nonTextMarkers)
        try container.encode(confidence, forKey: .confidence)
        var frame = container.nestedContainer(keyedBy: FrameKeys.self, forKey: .normalizedBox)
        try frame.encode(normalizedBox.origin.x, forKey: .x)
        try frame.encode(normalizedBox.origin.y, forKey: .y)
        try frame.encode(normalizedBox.size.width, forKey: .width)
        try frame.encode(normalizedBox.size.height, forKey: .height)
    }
}

public enum ScreenshotOCRQualityStatus: String, Codable, Equatable, Sendable {
    case good
    case lowConfidence
    case empty
    case failed
    case tooSmall
}

public struct ChatScreenshotExtractionReport: Codable, Equatable, Sendable {
    public let screenshotIndex: Int
    public let status: ScreenshotOCRQualityStatus
    public let averageConfidence: Float
    public let messageCount: Int
    public let failureNote: String?

    public init(
        screenshotIndex: Int,
        status: ScreenshotOCRQualityStatus,
        averageConfidence: Float,
        messageCount: Int,
        failureNote: String? = nil
    ) {
        self.screenshotIndex = screenshotIndex
        self.status = status
        self.averageConfidence = averageConfidence
        self.messageCount = messageCount
        self.failureNote = failureNote
    }
}

public enum ChatQualityNoticeKind: String, Codable, Equatable, Sendable {
    case lowOCRQuality
    case partialOCRFailure
    case insufficientContext
    case groupChatDetected
    case missingNonTextContent
    case sensitiveContentRedacted
    case sensitiveContentDetected
    case screenshotOverlapMerged
    case fallbackResponseFormat
}

public enum ChatQualityNoticeSeverity: String, Codable, Equatable, Sendable {
    case info
    case warning
}

public struct ChatQualityNotice: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let kind: ChatQualityNoticeKind
    public let severity: ChatQualityNoticeSeverity
    public let message: String

    public init(
        id: UUID = UUID(),
        kind: ChatQualityNoticeKind,
        severity: ChatQualityNoticeSeverity,
        message: String
    ) {
        self.id = id
        self.kind = kind
        self.severity = severity
        self.message = message
    }
}

public struct ChatConversationContext: Codable, Equatable, Sendable {
    public let chatTitle: String?
    public let conversationKind: ChatConversationKind
    public let messages: [ChatMessageSegment]
    public let screenshotReports: [ChatScreenshotExtractionReport]
    public let notices: [ChatQualityNotice]
    public let overlapDeduplicatedCount: Int
    public let formattedTranscript: String

    public init(
        chatTitle: String? = nil,
        conversationKind: ChatConversationKind,
        messages: [ChatMessageSegment],
        screenshotReports: [ChatScreenshotExtractionReport],
        notices: [ChatQualityNotice] = [],
        overlapDeduplicatedCount: Int = 0,
        formattedTranscript: String
    ) {
        self.chatTitle = chatTitle
        self.conversationKind = conversationKind
        self.messages = messages
        self.screenshotReports = screenshotReports
        self.notices = notices
        self.overlapDeduplicatedCount = overlapDeduplicatedCount
        self.formattedTranscript = formattedTranscript
    }
}

public enum IntentConfidence: String, Codable, Equatable, Sendable {
    case high
    case medium
    case low

    public var displayTitle: String {
        switch self {
        case .high:
            return "较明确"
        case .medium:
            return "中等（建议结合背景）"
        case .low:
            return "较低（信息有限）"
        }
    }

    public func capped(at maximum: IntentConfidence) -> IntentConfidence {
        switch (self, maximum) {
        case (_, .low):
            return .low
        case (.high, .medium):
            return .medium
        default:
            return self
        }
    }
}

public struct ChatReplySuggestion: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let strategy: String
    public let tone: String
    public let replyText: String
    public let rationale: String

    public init(
        id: UUID = UUID(),
        strategy: String,
        tone: String,
        replyText: String,
        rationale: String
    ) {
        self.id = id
        self.strategy = strategy
        self.tone = tone
        self.replyText = replyText
        self.rationale = rationale
    }
}

public struct ChatIntentAnalysisResult: Codable, Equatable, Sendable {
    public let disclaimer: String
    public let conversationKind: ChatConversationKind
    public let addressedStatus: ChatAddresseeStatus
    public let addressedExplanation: String?
    public let confidence: IntentConfidence
    public let intentSummary: String
    public let keySignals: [String]
    public let uncertainties: [String]
    public let replySuggestions: [ChatReplySuggestion]
    public let notices: [ChatQualityNotice]
    public let usedFallbackFormat: Bool

    public init(
        disclaimer: String = WeChatChatAnalysisSupport.referenceDisclaimer,
        conversationKind: ChatConversationKind,
        addressedStatus: ChatAddresseeStatus = .uncertain,
        addressedExplanation: String? = nil,
        confidence: IntentConfidence,
        intentSummary: String,
        keySignals: [String] = [],
        uncertainties: [String] = [],
        replySuggestions: [ChatReplySuggestion],
        notices: [ChatQualityNotice] = [],
        usedFallbackFormat: Bool = false
    ) {
        self.disclaimer = disclaimer
        self.conversationKind = conversationKind
        self.addressedStatus = addressedStatus
        self.addressedExplanation = addressedExplanation
        self.confidence = confidence
        self.intentSummary = intentSummary
        self.keySignals = keySignals
        self.uncertainties = uncertainties
        self.replySuggestions = replySuggestions
        self.notices = notices
        self.usedFallbackFormat = usedFallbackFormat
    }

    private enum CodingKeys: String, CodingKey {
        case disclaimer, conversationKind, addressedStatus, addressedExplanation
        case confidence, intentSummary, keySignals, uncertainties
        case replySuggestions, notices, usedFallbackFormat
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        disclaimer = try container.decode(String.self, forKey: .disclaimer)
        conversationKind = try container.decode(ChatConversationKind.self, forKey: .conversationKind)
        addressedStatus = try container.decodeIfPresent(ChatAddresseeStatus.self, forKey: .addressedStatus) ?? .uncertain
        addressedExplanation = try container.decodeIfPresent(String.self, forKey: .addressedExplanation)
        confidence = try container.decode(IntentConfidence.self, forKey: .confidence)
        intentSummary = try container.decode(String.self, forKey: .intentSummary)
        keySignals = try container.decodeIfPresent([String].self, forKey: .keySignals) ?? []
        uncertainties = try container.decodeIfPresent([String].self, forKey: .uncertainties) ?? []
        replySuggestions = try container.decode([ChatReplySuggestion].self, forKey: .replySuggestions)
        notices = try container.decodeIfPresent([ChatQualityNotice].self, forKey: .notices) ?? []
        usedFallbackFormat = try container.decodeIfPresent(Bool.self, forKey: .usedFallbackFormat) ?? false
    }
}

public enum WeChatChatAnalysisError: Error, Equatable, Sendable {
    case noScreenshots
    case tooManyScreenshots
    case invalidImageFile
    case imageTooLarge
    case ocrFailed
    case noReadableChatContent
    case backendMissingCloudKey
    case backendLocalNotReady
    case serviceUnavailable
    case emptyModelResponse
    case cancelled
}
