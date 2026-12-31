import CoreGraphics
import Foundation

public enum WeChatBubbleTone: String, Codable, Equatable, Sendable {
    case greenMe
    case blueMe
    case neutral
    case unknown
}

public struct WeChatOCRPageInput: Sendable {
    public let screenshotIndex: Int
    public let imageSize: CGSize
    public let observations: [VisionTextObservation]
    public let ocrFailed: Bool
    /// Optional tone hint keyed by normalized box matching.
    public let bubbleToneSampler: (@Sendable (CGRect) -> WeChatBubbleTone)?
    /// Optional ink luminance contrast sampler (`0...1`) for filtering faint background watermarks.
    public let inkContrastSampler: (@Sendable (CGRect) -> Float)?

    public init(
        screenshotIndex: Int,
        imageSize: CGSize,
        observations: [VisionTextObservation],
        ocrFailed: Bool = false,
        bubbleToneSampler: (@Sendable (CGRect) -> WeChatBubbleTone)? = nil,
        inkContrastSampler: (@Sendable (CGRect) -> Float)? = nil
    ) {
        self.screenshotIndex = screenshotIndex
        self.imageSize = imageSize
        self.observations = observations
        self.ocrFailed = ocrFailed
        self.bubbleToneSampler = bubbleToneSampler
        self.inkContrastSampler = inkContrastSampler
    }
}

public protocol WeChatScreenshotExtracting: Sendable {
    func extractContext(from images: [CGImage]) async throws -> ChatConversationContext
}

public final class WeChatScreenshotContextExtractor: WeChatScreenshotExtracting, @unchecked Sendable {
    public let recognizer: any VisionTextRecognizing
    public let maximumDimension: Int
    public let lowConfidenceThreshold: Float

    private static let groupTitleRegex = try! NSRegularExpression(pattern: #"[\(（]\s*\d+\s*[\)）]\s*$"#)
    private static let timeOnlyRegex = try! NSRegularExpression(pattern: #"^\d{1,2}:\d{2}$"#)
    private static let dateTimeRegex = try! NSRegularExpression(
        pattern: #"(?:昨天|前天|星期[一二三四五六日天]|周[一二三四五六日天]|\d{1,2}月\d{1,2}日|\d{4}年\d{1,2}月\d{1,2}日|\d{4}[-/]\d{1,2}[-/]\d{1,2}).{0,8}\d{1,2}:\d{2}|(?:上午|下午|晚上|凌晨|中午)\s*\d{1,2}:\d{2}"#
    )
    private static let voiceDurationRegex = try! NSRegularExpression(pattern: #"^(\d{1,3})\s*["”″'']$"#)
    private static let voiceBracketRegex = try! NSRegularExpression(pattern: #"\[语音\]|语音转文字失败|转文字失败"#)
    private static let atMentionRegex = try! NSRegularExpression(pattern: #"(?:^|\s)@[^\s@.，。,；;：:]{1,16}"#)
    private static let corporateWatermarkRegex = try! NSRegularExpression(pattern: #"^([^\s@＠]{2,10})[@＠][^\s@＠.]{2,16}(?:\s*\d{2,8})?$"#)
    private static let digitsOnlyRegex = try! NSRegularExpression(pattern: #"^\d+$"#)
    private static let punctuationOnlyChars = CharacterSet.whitespacesAndNewlines
        .union(.punctuationCharacters)
        .union(.symbols)
    private static let statusBarCarrierTokens: Set<String> = [
        "5G", "4G", "3G", "LTE", "Wi-Fi", "WLAN",
        "中国移动", "中国联通", "中国电信", "无服务", "飞行模式"
    ]
    private static let groupTitleKeywords: [String] = [
        "小组", "讨论组", "项目组", "工作组", "研发组", "产品组", "运营组", "设计组", "专项组",
        "群聊", "项目群", "工作群", "交流群", "沟通群", "通知群", "同步群", "对接群",
        "小分队", "委员会", "团队"
    ]
    private static let nonSpeakerLeadInSuffixes: [String] = [
        "如下", "以下", "说明", "提示", "注意", "备注", "总结", "步骤", "原因",
        "清单", "安排", "通知", "公告", "例如", "比如", "包括", "详情", "内容",
        "链接", "密码", "验证码", "账号", "地址", "电话", "时间", "地点"
    ]
    private static let sentencePunctuationChars: Set<Character> = ["。", "！", "？", "!", "?", "，", ","]

    private static let navNoiseTokens: Set<String> = [
        "<", "〈", "‹", "←", "返回", "...", "…", "•••", "···", "+", "更多"
    ]
    private static let inputChromePhrases: [String] = [
        "按住 说话", "按住说话", "发送", "发消息", "输入消息", "微信输入法", "语音输入", "取消"
    ]
    private static let systemPhrases: [String] = [
        "撤回了一条消息", "拍了拍", "开启了朋友验证", "以上是打招呼的内容",
        "你们已经是好友", "加入了群聊", "移出了群聊", "修改群名为", "邀请你加入",
        "当前群聊人数较多"
    ]

    public init(
        recognizer: any VisionTextRecognizing = VisionFrameworkRecognizer(
            recognitionLanguages: ScreenshotTranslateSupport.recognitionLanguages
        ),
        maximumDimension: Int = 2_560,
        lowConfidenceThreshold: Float = 0.42
    ) {
        self.recognizer = recognizer
        self.maximumDimension = max(256, maximumDimension)
        self.lowConfidenceThreshold = min(max(lowConfidenceThreshold, 0), 1)
    }

    public func extractContext(from images: [CGImage]) async throws -> ChatConversationContext {
        guard !images.isEmpty else {
            throw WeChatChatAnalysisError.noScreenshots
        }
        guard images.count <= WeChatChatAnalysisSupport.maxScreenshots else {
            throw WeChatChatAnalysisError.tooManyScreenshots
        }

        var pages: [WeChatOCRPageInput] = []
        pages.reserveCapacity(images.count)

        for (offset, image) in images.enumerated() {
            try Task.checkCancellation()
            let index = offset + 1
            let ocrImage = CGImageUtilities.downsample(image, maximumDimension: maximumDimension) ?? image
            let imageSize = CGSize(width: ocrImage.width, height: ocrImage.height)
            let sendable = SendableChatImage(image: ocrImage)
            do {
                let observations = try await recognizeObservations(from: ocrImage)
                pages.append(WeChatOCRPageInput(
                    screenshotIndex: index,
                    imageSize: imageSize,
                    observations: observations,
                    ocrFailed: false,
                    bubbleToneSampler: { normalizedBox in
                        Self.sampleBubbleTone(in: sendable.image, normalizedBox: normalizedBox)
                    },
                    inkContrastSampler: { normalizedBox in
                        Self.sampleInkContrast(in: sendable.image, normalizedBox: normalizedBox)
                    }
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                pages.append(WeChatOCRPageInput(
                    screenshotIndex: index,
                    imageSize: imageSize,
                    observations: [],
                    ocrFailed: true
                ))
            }
        }

        return try Self.buildContext(
            from: pages,
            lowConfidenceThreshold: lowConfidenceThreshold
        )
    }

    public static func buildContext(
        from pages: [WeChatOCRPageInput],
        lowConfidenceThreshold: Float = 0.42
    ) throws -> ChatConversationContext {
        guard !pages.isEmpty else {
            throw WeChatChatAnalysisError.noScreenshots
        }

        var allMessages: [ChatMessageSegment] = []
        var reports: [ChatScreenshotExtractionReport] = []
        var detectedTitle: String?
        var isGroupByTitle = false
        var watermarkSelfNameVotes: [String: Int] = [:]
        var failedIndices: [Int] = []
        var lowConfidenceIndices: [Int] = []
        var anyOCRException = false
        var overlapMergedTotal = 0
        var lastPageMessages: [ChatMessageSegment] = []
        var hasSeenPreviousSuccess = false

        for page in pages.sorted(by: { $0.screenshotIndex < $1.screenshotIndex }) {
            if page.ocrFailed {
                anyOCRException = true
                failedIndices.append(page.screenshotIndex)
                reports.append(ChatScreenshotExtractionReport(
                    screenshotIndex: page.screenshotIndex,
                    status: .failed,
                    averageConfidence: 0,
                    messageCount: 0,
                    failureNote: "识别过程出错，未能读取文字。"
                ))
                continue
            }

            let isTooSmall = page.imageSize.width > 0 && page.imageSize.height > 0
                && (page.imageSize.width < 120 || page.imageSize.height < 120)
            let parsed = parsePage(page)

            if detectedTitle == nil, let title = parsed.chatTitle {
                detectedTitle = title
            }
            if parsed.isGroupByTitle {
                isGroupByTitle = true
            }
            for (name, count) in parsed.watermarkSelfNameVotes {
                watermarkSelfNameVotes[name, default: 0] += count
            }

            if parsed.messages.isEmpty {
                failedIndices.append(page.screenshotIndex)
                reports.append(ChatScreenshotExtractionReport(
                    screenshotIndex: page.screenshotIndex,
                    status: isTooSmall ? .tooSmall : .empty,
                    averageConfidence: parsed.averageConfidence,
                    messageCount: 0,
                    failureNote: isTooSmall ? "截图尺寸过小，未能提取聊天文字。" : "未识别到可用聊天气泡。"
                ))
                continue
            }

            var pageMessages = parsed.messages
            if hasSeenPreviousSuccess && !lastPageMessages.isEmpty {
                let overlap = findOverlapLength(previous: lastPageMessages, current: pageMessages)
                if overlap > 0 {
                    pageMessages = Array(pageMessages.dropFirst(overlap))
                    overlapMergedTotal += overlap
                }
            }

            let isLowQuality = parsed.averageConfidence < lowConfidenceThreshold
                || parsed.lowConfidenceRatio >= 0.50
            if isLowQuality {
                lowConfidenceIndices.append(page.screenshotIndex)
            }
            reports.append(ChatScreenshotExtractionReport(
                screenshotIndex: page.screenshotIndex,
                status: isLowQuality ? .lowConfidence : .good,
                averageConfidence: parsed.averageConfidence,
                messageCount: parsed.messages.count,
                failureNote: isLowQuality ? "部分文字置信度偏低，建议核对。" : nil
            ))

            if !parsed.messages.isEmpty {
                lastPageMessages = parsed.messages
                hasSeenPreviousSuccess = true
            }
            allMessages.append(contentsOf: pageMessages)
        }

        if allMessages.isEmpty {
            if anyOCRException {
                throw WeChatChatAnalysisError.ocrFailed
            }
            throw WeChatChatAnalysisError.noReadableChatContent
        }

        let conversationKind = inferConversationKind(
            isGroupByTitle: isGroupByTitle,
            messages: allMessages
        )

        var notices: [ChatQualityNotice] = []
        if !failedIndices.isEmpty {
            notices.append(ChatQualityNotice(
                kind: .partialOCRFailure,
                severity: .warning,
                message: WeChatChatAnalysisSupport.partialOCRFailureCopy(indices: failedIndices)
            ))
        }
        if !lowConfidenceIndices.isEmpty {
            notices.append(ChatQualityNotice(
                kind: .lowOCRQuality,
                severity: .warning,
                message: WeChatChatAnalysisSupport.lowOCRQualityNoticeCopy
            ))
        }
        if overlapMergedTotal > 0 {
            notices.append(ChatQualityNotice(
                kind: .screenshotOverlapMerged,
                severity: .info,
                message: WeChatChatAnalysisSupport.overlapMergedCopy(count: overlapMergedTotal)
            ))
        }
        if conversationKind == .group {
            notices.append(ChatQualityNotice(
                kind: .groupChatDetected,
                severity: .info,
                message: WeChatChatAnalysisSupport.groupChatDetectedNoticeCopy
            ))
        }
        let hasNonText = allMessages.contains { !$0.nonTextMarkers.isEmpty }
        if hasNonText {
            notices.append(ChatQualityNotice(
                kind: .missingNonTextContent,
                severity: .warning,
                message: WeChatChatAnalysisSupport.missingNonTextContentNoticeCopy
            ))
        }
        if isContextInsufficient(allMessages) {
            notices.append(ChatQualityNotice(
                kind: .insufficientContext,
                severity: .warning,
                message: WeChatChatAnalysisSupport.insufficientContextNoticeCopy
            ))
        }

        let inferredSelfName = watermarkSelfNameVotes
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .first?
            .key
        let transcript = formatTranscript(
            messages: allMessages,
            chatTitle: detectedTitle,
            inferredSelfName: inferredSelfName
        )
        return ChatConversationContext(
            chatTitle: detectedTitle,
            conversationKind: conversationKind,
            messages: allMessages,
            screenshotReports: reports,
            notices: notices,
            overlapDeduplicatedCount: overlapMergedTotal,
            formattedTranscript: transcript
        )
    }

    public static func sampleBubbleTone(in image: CGImage, normalizedBox: CGRect) -> WeChatBubbleTone {
        guard image.width >= 16, image.height >= 16 else { return .unknown }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let clamped = normalizedBox.standardized.intersection(unit)
        guard !clamped.isNull, !clamped.isEmpty else { return .unknown }

        // Expand slightly around the OCR box to capture the chat bubble background pixels.
        let expanded = clamped.insetBy(dx: -0.02, dy: -0.012).intersection(unit)
        let pixelRect = CGRect(
            x: expanded.minX * CGFloat(image.width),
            y: expanded.minY * CGFloat(image.height),
            width: expanded.width * CGFloat(image.width),
            height: expanded.height * CGFloat(image.height)
        )
        guard let cropped = CGImageUtilities.crop(image, rectInLowerLeftPixels: pixelRect) else {
            return .unknown
        }

        let sampleSide = 12
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: sampleSide,
            height: sampleSide,
            bitsPerComponent: 8,
            bytesPerRow: sampleSide * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return .unknown }
        context.interpolationQuality = .low
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: sampleSide, height: sampleSide))
        guard let data = context.data else { return .unknown }

        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let totalPixels = sampleSide * sampleSide
        var greenHits = 0
        var blueHits = 0
        var validSamples = 0
        for index in 0..<totalPixels {
            let offset = index * 4
            let r = Float(bytes[offset]) / 255.0
            let g = Float(bytes[offset + 1]) / 255.0
            let b = Float(bytes[offset + 2]) / 255.0
            let a = Float(bytes[offset + 3]) / 255.0
            guard a > 0.5 else { continue }
            validSamples += 1
            // WeChat Light bubble (#95EC69) and Dark bubble (#2B9E5B / #3EB575).
            if g > r + 0.08 && g > b + 0.08 && g > 0.35 {
                greenHits += 1
            } else if (b > r + 0.08 && b >= g - 0.02 && b > 0.45)
                || (b > r + 0.10 && b > g + 0.05 && b > 0.30) {
                // Enterprise WeChat / Lark / DingTalk light-blue and dark-mode navy-blue self bubbles.
                blueHits += 1
            }
        }
        guard validSamples > 0 else { return .unknown }
        if Float(greenHits) / Float(validSamples) >= 0.22 {
            return .greenMe
        }
        if Float(blueHits) / Float(validSamples) >= 0.22 {
            return .blueMe
        }
        return .neutral
    }

    public static func sampleInkContrast(in image: CGImage, normalizedBox: CGRect) -> Float {
        guard image.width >= 16, image.height >= 16 else { return 1.0 }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let clamped = normalizedBox.standardized.intersection(unit)
        guard !clamped.isNull, !clamped.isEmpty else { return 1.0 }

        let expanded = clamped.insetBy(dx: -0.004, dy: -0.004).intersection(unit)
        let pixelRect = CGRect(
            x: expanded.minX * CGFloat(image.width),
            y: expanded.minY * CGFloat(image.height),
            width: expanded.width * CGFloat(image.width),
            height: expanded.height * CGFloat(image.height)
        )
        guard let cropped = CGImageUtilities.crop(image, rectInLowerLeftPixels: pixelRect) else {
            return 1.0
        }

        let width = 24
        let height = 12
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return 1.0 }
        context.interpolationQuality = .low
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return 1.0 }

        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var samples = Array(UnsafeBufferPointer(start: bytes, count: width * height))
        samples.sort()
        guard samples.count >= 10 else { return 1.0 }
        let p05 = samples[Int(Double(samples.count - 1) * 0.05)]
        let p95 = samples[Int(Double(samples.count - 1) * 0.95)]
        return Float(Int(p95) - Int(p05)) / 255.0
    }

    // MARK: - Private helpers

    private func recognizeObservations(from image: CGImage) async throws -> [VisionTextObservation] {
        let initial = try await recognizer.recognize(image: image, level: .accurate)
        if !initial.isEmpty {
            return initial
        }
        guard max(image.width, image.height) < 1_600,
              image.width >= 8,
              image.height >= 8,
              let padded = CGImageUtilities.paddedForOCRWithLayout(image) else {
            return initial
        }
        let retry = try await recognizer.recognize(image: padded.image, level: .accurate)
        return retry.compactMap { obs in
            guard let mapped = ScreenshotOCRAssembler.remapBoundingBox(
                obs.boundingBox,
                fromContentRect: padded.contentNormalizedRect
            ) else {
                return nil
            }
            return VisionTextObservation(
                text: obs.text,
                boundingBox: mapped,
                confidence: obs.confidence,
                rotationDegrees: obs.rotationDegrees
            )
        }
    }

    private struct PageParseOutput {
        let chatTitle: String?
        let isGroupByTitle: Bool
        let watermarkSelfNameVotes: [String: Int]
        let messages: [ChatMessageSegment]
        let averageConfidence: Float
        let lowConfidenceRatio: Float
    }

    private struct TextBlock {
        var text: String
        var box: CGRect
        var lineCount: Int
        var confidence: Float
        var tone: WeChatBubbleTone
        var isQuoteBody: Bool = false
    }

    private static func parsePage(_ page: WeChatOCRPageInput) -> PageParseOutput {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let cleaned: [VisionTextObservation] = page.observations.compactMap { obs in
            let trimmed = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let box = obs.boundingBox.standardized.intersection(unit)
            guard !trimmed.isEmpty, !box.isNull, !box.isEmpty,
                  box.width > 0.001, box.height > 0.001 else {
                return nil
            }
            return VisionTextObservation(
                text: trimmed,
                boundingBox: box,
                confidence: min(max(obs.confidence, 0), 1),
                rotationDegrees: obs.rotationDegrees
            )
        }
        guard !cleaned.isEmpty else {
            return PageParseOutput(
                chatTitle: nil,
                isGroupByTitle: false,
                watermarkSelfNameVotes: [:],
                messages: [],
                averageConfidence: 0,
                lowConfidenceRatio: 0
            )
        }

        let watermarkSelfNameVotes = extractWatermarkSelfNameVotes(from: cleaned)

        // Separate top nav bar title, status bar chrome, bottom input chrome, and chat body.
        var navCandidates: [VisionTextObservation] = []
        var bodyObservations: [VisionTextObservation] = []

        for obs in cleaned {
            let midY = obs.boundingBox.midY
            let trimmed = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if midY > 0.945 {
                // Drop only genuine mobile status-bar chrome; preserve top messages in desktop crops.
                if isStatusBarChrome(trimmed) {
                    continue
                }
                bodyObservations.append(obs)
                continue
            }
            if midY >= 0.875 && midY <= 0.945 {
                if navNoiseTokens.contains(trimmed) {
                    continue
                }
                let bubbleTone = page.bubbleToneSampler?(obs.boundingBox) ?? .unknown
                if isUsefulTitleCandidate(obs) && !isSelfTone(bubbleTone) {
                    navCandidates.append(obs)
                    continue
                }
                bodyObservations.append(obs)
                continue
            }
            if midY < 0.095 && isInputChrome(obs.text) {
                continue
            }
            bodyObservations.append(obs)
        }

        // Filter tiled diagonal / low-contrast / corporate-pattern background watermarks
        // BEFORE computing confidence stats or assembling chat bubbles.
        bodyObservations = filterWatermarks(
            from: bodyObservations,
            inkContrastSampler: page.inkContrastSampler
        )

        let navTitle = navCandidates
            .sorted { abs($0.boundingBox.midX - 0.5) < abs($1.boundingBox.midX - 0.5) }
            .first?
            .text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isGroupTitle = navTitle.map(matchesGroupTitle) ?? false

        let averageConfidence = bodyObservations.isEmpty
            ? cleaned.reduce(Float(0)) { $0 + $1.confidence } / Float(cleaned.count)
            : bodyObservations.reduce(Float(0)) { $0 + $1.confidence } / Float(bodyObservations.count)
        let lowCount = bodyObservations.filter { $0.confidence < 0.40 }.count
        let lowRatio = bodyObservations.isEmpty ? 0 : Float(lowCount) / Float(bodyObservations.count)

        let blocks = assembleChatBlocks(
            from: bodyObservations,
            bubbleToneSampler: page.bubbleToneSampler
        )

        var messages: [ChatMessageSegment] = []
        var pendingTimestamp: String?
        var pendingGroupSender: String?
        var index = 0

        while index < blocks.count {
            let block = blocks[index]
            let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                index += 1
                continue
            }

            // Centered timestamp line.
            if isCentered(block.box), isTimestampText(text) {
                pendingTimestamp = text
                pendingGroupSender = nil
                index += 1
                continue
            }

            // System notice (recall, poke, friend request, etc.).
            if isCentered(block.box) && isSystemMessageText(text) {
                let markers = detectNonTextMarkers(in: text, isSystem: true)
                messages.append(ChatMessageSegment(
                    screenshotIndex: page.screenshotIndex,
                    role: .system,
                    text: text,
                    timestampText: pendingTimestamp,
                    nonTextMarkers: markers,
                    confidence: block.confidence,
                    normalizedBox: block.box
                ))
                pendingTimestamp = nil
                pendingGroupSender = nil
                index += 1
                continue
            }

            // Group-chat nickname directly above a left-aligned bubble.
            if index + 1 < blocks.count {
                let nextBlock = blocks[index + 1]
                if looksLikeGroupNickname(
                    block,
                    above: nextBlock,
                    isGroupByTitle: isGroupTitle
                ) {
                    pendingGroupSender = text
                    index += 1
                    continue
                }
            }

            // Quote-reply block (header-only line + quoted body + reply, or inline quote + reply).
            if let quoteHeader = parseQuoteHeader(from: text) {
                if quoteHeader.inlineBody.isEmpty, index + 2 < blocks.count {
                    let quotedBlock = blocks[index + 1]
                    let replyBlock = blocks[index + 2]
                    let quoteGap = block.box.minY - quotedBlock.box.maxY
                    let replyGap = quotedBlock.box.minY - replyBlock.box.maxY
                    let replyLineH = replyBlock.box.height / CGFloat(max(1, replyBlock.lineCount))
                    let sameSide = resolveSpeakerRole(for: block) == resolveSpeakerRole(for: replyBlock)
                    let validBodies = !isTimestampText(quotedBlock.text)
                        && !isSystemMessageText(quotedBlock.text)
                        && !isTimestampText(replyBlock.text)
                        && !isSystemMessageText(replyBlock.text)
                        && parseQuoteHeader(from: replyBlock.text) == nil
                    let aligned = abs(block.box.minX - quotedBlock.box.minX) <= 0.06
                    let sizeOrStyleMatch = block.box.height <= replyLineH * 1.02
                        || isWeComStyleNickname(quoteHeader.speaker)
                        || pendingGroupSender != nil

                    if sameSide
                        && validBodies
                        && quoteGap >= -0.01 && quoteGap <= max(0.055, block.box.height * 1.3)
                        && replyGap >= -0.01 && replyGap <= max(0.085, replyLineH * 1.5)
                        && aligned
                        && sizeOrStyleMatch {
                        let baseRole = resolveSpeakerRole(for: replyBlock)
                        let finalRole: ChatMessageRole
                        if case .other = baseRole, let nickname = pendingGroupSender {
                            finalRole = .groupMember(name: nickname)
                        } else {
                            finalRole = baseRole
                        }
                        let markers = detectNonTextMarkers(in: replyBlock.text, isSystem: false)
                        messages.append(ChatMessageSegment(
                            screenshotIndex: page.screenshotIndex,
                            role: finalRole,
                            text: replyBlock.text,
                            timestampText: pendingTimestamp,
                            quotedSpeaker: quoteHeader.speaker,
                            quotedText: quotedBlock.text,
                            nonTextMarkers: markers,
                            confidence: (block.confidence + quotedBlock.confidence + replyBlock.confidence) / 3,
                            normalizedBox: block.box.union(quotedBlock.box).union(replyBlock.box)
                        ))
                        pendingGroupSender = nil
                        pendingTimestamp = nil
                        index += 3
                        continue
                    }
                } else if !quoteHeader.inlineBody.isEmpty, index + 1 < blocks.count {
                    let replyBlock = blocks[index + 1]
                    let replyGap = block.box.minY - replyBlock.box.maxY
                    let quoteLineH = block.box.height / CGFloat(max(1, block.lineCount))
                    let replyLineH = replyBlock.box.height / CGFloat(max(1, replyBlock.lineCount))
                    let sameSide = resolveSpeakerRole(for: block) == resolveSpeakerRole(for: replyBlock)
                    let validReply = !isTimestampText(replyBlock.text)
                        && !isSystemMessageText(replyBlock.text)
                        && parseQuoteHeader(from: replyBlock.text) == nil
                    let sizeOrStyleMatch = quoteLineH < replyLineH * 0.92
                        || (isWeComStyleNickname(quoteHeader.speaker) && quoteLineH <= replyLineH * 1.0)
                        || pendingGroupSender != nil

                    if sameSide
                        && validReply
                        && replyGap >= -0.01 && replyGap <= max(0.075, replyLineH * 1.4)
                        && sizeOrStyleMatch {
                        let baseRole = resolveSpeakerRole(for: replyBlock)
                        let finalRole: ChatMessageRole
                        if case .other = baseRole, let nickname = pendingGroupSender {
                            finalRole = .groupMember(name: nickname)
                        } else {
                            finalRole = baseRole
                        }
                        let markers = detectNonTextMarkers(in: replyBlock.text, isSystem: false)
                        messages.append(ChatMessageSegment(
                            screenshotIndex: page.screenshotIndex,
                            role: finalRole,
                            text: replyBlock.text,
                            timestampText: pendingTimestamp,
                            quotedSpeaker: quoteHeader.speaker,
                            quotedText: quoteHeader.inlineBody,
                            nonTextMarkers: markers,
                            confidence: (block.confidence + replyBlock.confidence) / 2,
                            normalizedBox: block.box.union(replyBlock.box)
                        ))
                        pendingGroupSender = nil
                        pendingTimestamp = nil
                        index += 2
                        continue
                    }
                }
            }

            let baseRole = resolveSpeakerRole(for: block)
            let finalRole: ChatMessageRole
            if case .other = baseRole, let nickname = pendingGroupSender {
                finalRole = .groupMember(name: nickname)
            } else {
                finalRole = baseRole
            }
            pendingGroupSender = nil

            let markers = detectNonTextMarkers(in: text, isSystem: false)
            messages.append(ChatMessageSegment(
                screenshotIndex: page.screenshotIndex,
                role: finalRole,
                text: text,
                timestampText: pendingTimestamp,
                nonTextMarkers: markers,
                confidence: block.confidence,
                normalizedBox: block.box
            ))
            pendingTimestamp = nil
            index += 1
        }

        return PageParseOutput(
            chatTitle: navTitle,
            isGroupByTitle: isGroupTitle,
            watermarkSelfNameVotes: watermarkSelfNameVotes,
            messages: messages,
            averageConfidence: averageConfidence,
            lowConfidenceRatio: lowRatio
        )
    }

    private static func assembleChatBlocks(
        from observations: [VisionTextObservation],
        bubbleToneSampler: (@Sendable (CGRect) -> WeChatBubbleTone)?
    ) -> [TextBlock] {
        guard !observations.isEmpty else { return [] }
        let ordered = ScreenshotOCRAssembler.readingOrder(observations)

        // Step 1: group horizontally adjacent tokens on the same visual line.
        var lineBlocks: [TextBlock] = []
        var activeText = ""
        var activeBox = CGRect.zero
        var activeConfSum: Float = 0
        var activeCount = 0

        func flushLine() {
            guard activeCount > 0, !activeText.isEmpty else { return }
            let tone = bubbleToneSampler?(activeBox) ?? .unknown
            lineBlocks.append(TextBlock(
                text: activeText,
                box: activeBox,
                lineCount: 1,
                confidence: activeConfSum / Float(activeCount),
                tone: tone
            ))
            activeText = ""
            activeBox = .zero
            activeConfSum = 0
            activeCount = 0
        }

        for obs in ordered {
            let text = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let box = obs.boundingBox.standardized
            guard !text.isEmpty else { continue }
            if activeCount == 0 {
                activeText = text
                activeBox = box
                activeConfSum = obs.confidence
                activeCount = 1
                continue
            }
            let sameLine = abs(activeBox.midY - box.midY) <= max(0.018, min(activeBox.height, box.height) * 0.55)
            let gap = box.minX - activeBox.maxX
            let maxInlineGap = max(min(activeBox.height, box.height) * 1.4, 0.032)
            if sameLine && gap >= -0.015 && gap <= maxInlineGap {
                activeText = joinInlineText(activeText, text)
                activeBox = activeBox.union(box)
                activeConfSum += obs.confidence
                activeCount += 1
            } else {
                flushLine()
                activeText = text
                activeBox = box
                activeConfSum = obs.confidence
                activeCount = 1
            }
        }
        flushLine()

        // Step 2: merge tightly wrapped lines inside the same bubble, avoiding
        // merging a group-chat nickname line, quote headers/bodies, or separate timestamps/bubbles.
        var merged: [TextBlock] = []
        for candidate in lineBlocks {
            guard let lastIndex = merged.indices.last else {
                merged.append(candidate)
                continue
            }
            let prev = merged[lastIndex]
            let prevLineH = prev.box.height / CGFloat(max(1, prev.lineCount))
            let candH = candidate.box.height
            let minH = min(prevLineH, candH)
            let maxH = max(prevLineH, candH)
            let heightSimilar = maxH > 0 && (minH / maxH) >= 0.80
            let avgH = (prevLineH + candH) * 0.5
            let verticalGap = prev.box.minY - candidate.box.maxY
            let tightGap = verticalGap >= -avgH * 0.2 && verticalGap <= avgH * 0.45
            let leftAligned = abs(prev.box.minX - candidate.box.minX) <= 0.025
            let rightAligned = abs(prev.box.maxX - candidate.box.maxX) <= 0.025
            let toneCompatible = prev.tone == .unknown || candidate.tone == .unknown || prev.tone == candidate.tone
            let prevNotMeta = !isTimestampText(prev.text) && !isSystemMessageText(prev.text) && !isVoiceOrMarkerOnly(prev.text)
            let candNotMeta = !isTimestampText(candidate.text) && !isSystemMessageText(candidate.text) && !isVoiceOrMarkerOnly(candidate.text)

            let prevQuoteHeader = parseQuoteHeader(from: prev.text)
            let candQuoteHeader = parseQuoteHeader(from: candidate.text)
            let isCandQuoteHeader = candQuoteHeader != nil
            let isPrevHeaderOnlyQuote = prevQuoteHeader?.inlineBody.isEmpty == true
            let breaksAfterQuoteBody = prev.isQuoteBody && (candH > prevLineH * 1.08 || candidate.box.minX < prev.box.minX - 0.008)
            let looksLikeNicknameAbove = prev.lineCount == 1
                && !isSelfTone(prev.tone)
                && prev.box.minX <= 0.30
                && !isCentered(prev.box)
                && prev.text.count <= 48
                && !endsWithSentenceOrColon(prev.text)
                && (prev.box.height < candH * 0.88
                    || (isWeComStyleNickname(prev.text) && prev.box.height <= candH * 1.05)
                    || isCandQuoteHeader)

            if heightSimilar
                && tightGap
                && (leftAligned || rightAligned)
                && toneCompatible
                && prevNotMeta
                && candNotMeta
                && !looksLikeNicknameAbove
                && !isCandQuoteHeader
                && !isPrevHeaderOnlyQuote
                && !breaksAfterQuoteBody {
                let totalLines = prev.lineCount + candidate.lineCount
                let combinedConf = (prev.confidence * Float(prev.lineCount) + candidate.confidence * Float(candidate.lineCount))
                    / Float(totalLines)
                let combinedBox = prev.box.union(candidate.box)
                let resolvedTone = isSelfTone(prev.tone) || isSelfTone(candidate.tone)
                    ? (prev.tone == .blueMe || candidate.tone == .blueMe ? .blueMe : .greenMe)
                    : (prev.tone == .unknown ? candidate.tone : prev.tone)
                merged[lastIndex] = TextBlock(
                    text: joinInlineText(prev.text, candidate.text),
                    box: combinedBox,
                    lineCount: totalLines,
                    confidence: combinedConf,
                    tone: resolvedTone,
                    isQuoteBody: prev.isQuoteBody
                )
            } else {
                var nextBlock = candidate
                let sameSide = resolveSpeakerRole(for: prev) == resolveSpeakerRole(for: candidate)
                if isPrevHeaderOnlyQuote && sameSide && verticalGap >= -0.01 && verticalGap <= max(0.055, prevLineH * 1.3) {
                    nextBlock.isQuoteBody = true
                }
                merged.append(nextBlock)
            }
        }
        return merged
    }

    private static func isSelfTone(_ tone: WeChatBubbleTone) -> Bool {
        tone == .greenMe || tone == .blueMe
    }

    private static func filterWatermarks(
        from observations: [VisionTextObservation],
        inkContrastSampler: (@Sendable (CGRect) -> Float)?
    ) -> [VisionTextObservation] {
        guard !observations.isEmpty else { return observations }

        // Layer 1: remove tilted observations (e.g. diagonal corporate screen watermarks).
        let horizontal = observations.filter { obs in
            guard let angle = obs.rotationDegrees else { return true }
            return abs(angle) < 5.5
        }
        var filtered = horizontal.isEmpty ? observations : horizontal

        // Layer 2: remove very faint low-contrast text (background watermarks blended into canvas).
        if let inkContrastSampler {
            let highContrast = filtered.filter { obs in
                let contrast = inkContrastSampler(obs.boundingBox)
                if contrast < 0.14 { return false }
                if contrast < 0.20 && obs.confidence < 0.65 { return false }
                return true
            }
            if !highContrast.isEmpty {
                filtered = highContrast
            }
        }

        // Layer 3: remove corporate watermark format (`姓名@公司 1234`) and scattered repeated low-confidence echoes.
        var frequency: [String: Int] = [:]
        var minMinXByText: [String: CGFloat] = [:]
        var maxMinXByText: [String: CGFloat] = [:]
        for obs in filtered {
            let key = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
            frequency[key, default: 0] += 1
            let x = obs.boundingBox.minX
            if let existingMin = minMinXByText[key] {
                minMinXByText[key] = min(existingMin, x)
            } else {
                minMinXByText[key] = x
            }
            if let existingMax = maxMinXByText[key] {
                maxMinXByText[key] = max(existingMax, x)
            } else {
                maxMinXByText[key] = x
            }
        }
        let withoutPatternNoise = filtered.filter { obs in
            let text = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if matches(regex: corporateWatermarkRegex, in: text) {
                return false
            }
            let count = frequency[text] ?? 0
            let xSpread = (maxMinXByText[text] ?? 0) - (minMinXByText[text] ?? 0)
            if count >= 2 && text.count <= 24 && xSpread >= 0.12 && obs.confidence < 0.65 {
                return false
            }
            if count >= 3 && text.count <= 24 && xSpread >= 0.08 && obs.confidence < 0.40 {
                return false
            }
            return true
        }
        return withoutPatternNoise.isEmpty ? filtered : withoutPatternNoise
    }

    private static func resolveSpeakerRole(for block: TextBlock) -> ChatMessageRole {
        let box = block.box
        if isSelfTone(block.tone) && box.maxX >= 0.55 {
            return .me
        }
        let leftMargin = box.minX
        let rightMargin = 1.0 - box.maxX
        if (rightMargin + 0.05 < leftMargin && box.midX > 0.52)
            || (box.minX >= 0.42 && box.maxX >= 0.72) {
            return .me
        }
        if (leftMargin + 0.05 < rightMargin && box.midX < 0.52)
            || box.minX <= 0.28 {
            if isSelfTone(block.tone) {
                return .me
            }
            return .other
        }
        if rightMargin < leftMargin - 0.02 {
            return .me
        }
        return .other
    }

    private static func looksLikeGroupNickname(
        _ candidate: TextBlock,
        above next: TextBlock,
        isGroupByTitle: Bool
    ) -> Bool {
        guard candidate.lineCount == 1,
              !isSelfTone(candidate.tone),
              !isSelfTone(next.tone),
              !isCentered(candidate.box),
              candidate.box.minX <= 0.30,
              candidate.box.width <= 0.85,
              next.box.minX <= 0.36 else {
            return false
        }
        let text = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 48,
              !isTimestampText(text),
              !isSystemMessageText(text),
              !isVoiceOrMarkerOnly(text),
              !endsWithSentenceOrColon(text) else {
            return false
        }
        let nextLineHeight = next.box.height / CGFloat(max(1, next.lineCount))
        let verticalGap = candidate.box.minY - next.box.maxY
        guard verticalGap >= -0.005, verticalGap <= max(0.065, nextLineHeight * 1.3) else {
            return false
        }
        let horizontalClose = abs(candidate.box.minX - next.box.minX) <= 0.08
        guard horizontalClose else { return false }
        if parseQuoteHeader(from: next.text) != nil {
            return candidate.box.height <= nextLineHeight * 1.12
        }
        if isGroupByTitle {
            return candidate.box.height <= nextLineHeight * 0.98
        }
        if isWeComStyleNickname(text) {
            return candidate.box.height <= nextLineHeight * 0.96
        }
        return candidate.box.height < nextLineHeight * 0.92
    }

    private static func isWeComStyleNickname(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48,
              !isTimestampText(trimmed),
              !isSystemMessageText(trimmed),
              !isVoiceOrMarkerOnly(trimmed),
              !endsWithSentenceOrColon(trimmed) else {
            return false
        }
        let hasOpenParen = trimmed.contains("(") || trimmed.contains("（")
        let hasCloseParen = trimmed.contains(")") || trimmed.contains("）")
            || trimmed.contains("]") || trimmed.contains("】")
        return hasOpenParen && hasCloseParen
    }

    private static func endsWithSentenceOrColon(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return sentencePunctuationChars.contains(last) || last == ":" || last == "："
    }

    private static func parseQuoteHeader(from text: String) -> (speaker: String, inlineBody: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isTimestampText(trimmed) else { return nil }
        // Split on the first top-level colon outside parentheses so times inside
        // WeCom nicknames like `乙同事 (阿乙 (01.01/09:00-01.02/18:00 请假)):` stay intact.
        var depth = 0
        var colonIndex: String.Index?
        for idx in trimmed.indices {
            let ch = trimmed[idx]
            if ch == "(" || ch == "（" {
                depth += 1
            } else if ch == ")" || ch == "）" {
                depth = max(0, depth - 1)
            } else if depth == 0 && (ch == ":" || ch == "：") {
                colonIndex = idx
                break
            }
        }
        guard let colonIndex else { return nil }
        let speaker = trimmed[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        let afterColon = trimmed.index(after: colonIndex)
        let inlineBody = trimmed[afterColon...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !speaker.isEmpty, speaker.count <= 48,
              !speaker.hasPrefix("["),
              !speaker.lowercased().hasPrefix("http"),
              !isTimestampText(speaker),
              !isSystemMessageText(speaker),
              !isVoiceOrMarkerOnly(speaker),
              !speaker.contains(where: { sentencePunctuationChars.contains($0) }),
              !nonSpeakerLeadInSuffixes.contains(where: { speaker.hasSuffix($0) }) else {
            return nil
        }
        let hasParens = speaker.contains("(") || speaker.contains(")") || speaker.contains("（") || speaker.contains("）")
        if speaker.count > 16 && !hasParens && speaker.contains(" ") {
            return nil
        }
        return (speaker: speaker, inlineBody: inlineBody)
    }

    private static func isStatusBarChrome(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if isTimestampText(trimmed) { return true }
        if navNoiseTokens.contains(trimmed) { return true }
        if matches(regex: digitsOnlyRegex, in: trimmed) { return true }
        if trimmed.hasSuffix("%") { return true }
        if statusBarCarrierTokens.contains(trimmed) { return true }
        return trimmed.count <= 2
    }

    private static func extractWatermarkSelfNameVotes(
        from observations: [VisionTextObservation]
    ) -> [String: Int] {
        var votes: [String: Int] = [:]
        for obs in observations {
            let text = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard let match = corporateWatermarkRegex.firstMatch(in: text, options: [], range: range),
                  match.numberOfRanges >= 2,
                  let nameRange = Range(match.range(at: 1), in: text) else {
                continue
            }
            let name = String(text[nameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty,
                  !matches(regex: digitsOnlyRegex, in: name),
                  !name.unicodeScalars.contains(where: { punctuationOnlyChars.contains($0) }) else {
                continue
            }
            votes[name, default: 0] += 1
        }
        return votes
    }

    private static func isUsefulTitleCandidate(_ obs: VisionTextObservation) -> Bool {
        if let angle = obs.rotationDegrees, abs(angle) >= 5.5 { return false }
        let trimmed = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 22 else { return false }
        if matches(regex: corporateWatermarkRegex, in: trimmed) { return false }
        if navNoiseTokens.contains(trimmed) { return false }
        if matches(regex: digitsOnlyRegex, in: trimmed) { return false }
        if isTimestampText(trimmed) { return false }
        if trimmed.contains(where: { sentencePunctuationChars.contains($0) || $0 == ":" || $0 == "：" }) {
            return false
        }
        let hasParen = trimmed.contains("(") || trimmed.contains("（")
        if hasParen
            && !matches(regex: groupTitleRegex, in: trimmed)
            && !groupTitleKeywords.contains(where: { trimmed.contains($0) }) {
            return false
        }
        // Support both centered mobile titles and left-aligned desktop WeCom titles.
        return obs.boundingBox.midX >= 0.08 && obs.boundingBox.midX <= 0.85
    }

    private static func isInputChrome(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if inputChromePhrases.contains(where: { trimmed.contains($0) }) { return true }
        return trimmed.count <= 2
    }

    private static func isCentered(_ box: CGRect) -> Bool {
        let leftMargin = box.minX
        let rightMargin = 1.0 - box.maxX
        return box.width <= 0.65
            && box.midX >= 0.35
            && box.midX <= 0.65
            && abs(leftMargin - rightMargin) <= 0.16
    }

    private static func matchesGroupTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if matches(regex: groupTitleRegex, in: trimmed) { return true }
        if groupTitleKeywords.contains(where: { trimmed.contains($0) }) { return true }
        return trimmed.count >= 3 && trimmed.hasSuffix("群")
    }

    private static func isTimestampText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 28 else { return false }
        return matches(regex: timeOnlyRegex, in: trimmed) || matches(regex: dateTimeRegex, in: trimmed)
    }

    private static func isSystemMessageText(_ text: String) -> Bool {
        systemPhrases.contains(where: { text.contains($0) })
    }

    private static func isVoiceOrMarkerOnly(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return matches(regex: voiceDurationRegex, in: trimmed)
            || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count <= 10)
    }

    private static func detectNonTextMarkers(in text: String, isSystem: Bool) -> [ChatNonTextMarker] {
        var markers: [ChatNonTextMarker] = []
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSystem && trimmed.contains("撤回了一条消息") {
            markers.append(.recalled)
            return markers
        }
        if let durationMatch = voiceDurationRegex.firstMatch(
            in: trimmed,
            options: [],
            range: NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        ), durationMatch.numberOfRanges > 1,
           let range = Range(durationMatch.range(at: 1), in: trimmed) {
            markers.append(.voiceWithoutTranscript(durationText: "\(trimmed[range])\""))
        } else if matches(regex: voiceBracketRegex, in: trimmed) {
            markers.append(.voiceWithoutTranscript(durationText: nil))
        }
        if trimmed.contains("[动画表情]") || trimmed.contains("[表情]") || trimmed.contains("表情包") {
            markers.append(.sticker)
        }
        if trimmed.contains("[图片]") {
            markers.append(.image)
        }
        if trimmed.contains("[视频]") {
            markers.append(.video)
        }
        if trimmed.contains("[转账]") || trimmed.contains("已收款") || trimmed.contains("待确认收款") {
            markers.append(.transfer)
        }
        if trimmed.contains("[微信红包]") || trimmed.contains("[红包]") {
            markers.append(.redPacket)
        }
        if trimmed.contains("[文件]") {
            markers.append(.file)
        }
        if trimmed.contains("[链接]") {
            markers.append(.link)
        }
        if trimmed.contains("[语音通话]") || trimmed.contains("[视频通话]")
            || trimmed.contains("对方已拒绝") || trimmed.contains("已取消") {
            markers.append(.call)
        }
        return markers
    }

    private static func inferConversationKind(
        isGroupByTitle: Bool,
        messages: [ChatMessageSegment]
    ) -> ChatConversationKind {
        if isGroupByTitle { return .group }
        let groupMembers = Set(messages.compactMap { msg -> String? in
            if case .groupMember(let name) = msg.role {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        })
        if !groupMembers.isEmpty { return .group }
        var mentions = Set<String>()
        for msg in messages {
            let ns = msg.text as NSString
            let range = NSRange(location: 0, length: ns.length)
            for match in atMentionRegex.matches(in: msg.text, options: [], range: range) {
                mentions.insert(ns.substring(with: match.range))
            }
        }
        if mentions.count >= 1 { return .group }
        var distinctNames = groupMembers
        for msg in messages {
            if let quoted = msg.quotedSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines),
               !quoted.isEmpty {
                distinctNames.insert(quoted)
            }
        }
        if distinctNames.count >= 2 { return .group }
        let hasOtherQuoteWithoutMe = messages.contains { $0.role == .other && $0.quotedSpeaker != nil }
            && !messages.contains { $0.role == .me }
        if hasOtherQuoteWithoutMe { return .unknown }
        if messages.contains(where: { $0.role == .other || $0.role == .me }) {
            return .direct
        }
        return .unknown
    }

    private static func findOverlapLength(
        previous: [ChatMessageSegment],
        current: [ChatMessageSegment]
    ) -> Int {
        let maxCandidate = min(6, min(previous.count, current.count))
        guard maxCandidate > 0 else { return 0 }
        for length in stride(from: maxCandidate, through: 1, by: -1) {
            let suffix = previous.suffix(length)
            let prefix = current.prefix(length)
            let allMatch = zip(suffix, prefix).allSatisfy { lhs, rhs in
                lhs.role == rhs.role
                    && normalizedForOverlap(lhs.text) == normalizedForOverlap(rhs.text)
                    && !normalizedForOverlap(lhs.text).isEmpty
            }
            if allMatch {
                return length
            }
        }
        return 0
    }

    private static func normalizedForOverlap(_ text: String) -> String {
        text.unicodeScalars
            .filter { !punctuationOnlyChars.contains($0) }
            .map(String.init)
            .joined()
            .lowercased()
    }

    private static func isContextInsufficient(_ messages: [ChatMessageSegment]) -> Bool {
        let conversational = messages.filter { $0.role != .system }
        let counterparty = conversational.filter { $0.role.isCounterparty }
        guard !counterparty.isEmpty else { return true }

        let meaningfulCounterpartyText = counterparty.contains { msg in
            let stripped = msg.text.trimmingCharacters(in: punctuationOnlyChars)
            return !stripped.isEmpty && !isVoiceOrMarkerOnly(msg.text)
        }
        if !meaningfulCounterpartyText { return true }

        let totalChars = conversational.reduce(0) { total, msg in
            total + msg.text.filter { !$0.isWhitespace }.count
        }
        return conversational.count <= 1 && totalChars <= 12
    }

    private static func formatTranscript(
        messages: [ChatMessageSegment],
        chatTitle: String?,
        inferredSelfName: String? = nil
    ) -> String {
        var lines: [String] = []
        if let chatTitle, !chatTitle.isEmpty {
            lines.append("会话标题：\(chatTitle)")
        }
        var currentScreenshot: Int?
        for msg in messages {
            if currentScreenshot != msg.screenshotIndex {
                currentScreenshot = msg.screenshotIndex
                lines.append("[截图 \(msg.screenshotIndex)]")
            }
            if let timestamp = msg.timestampText, !timestamp.isEmpty {
                lines.append("[时间] \(timestamp)")
            }
            var body = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !msg.nonTextMarkers.isEmpty {
                let markerText = msg.nonTextMarkers.map(\.transcriptNotation).joined(separator: " ")
                if isVoiceOrMarkerOnly(body) || body.isEmpty {
                    body = markerText
                } else if !body.contains(markerText) {
                    body += " \(markerText)"
                }
            }
            if let selfName = inferredSelfName, !selfName.isEmpty {
                body = annotateSelfMentions(in: body, selfName: selfName)
            }
            if let quotedSpeaker = msg.quotedSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines),
               !quotedSpeaker.isEmpty {
                let annotatedSpeaker: String
                if let selfName = inferredSelfName,
                   matchesSelfName(quotedSpeaker, selfName: selfName),
                   !quotedSpeaker.contains("（我）") {
                    annotatedSpeaker = "\(quotedSpeaker)（我）"
                } else {
                    annotatedSpeaker = quotedSpeaker
                }
                let quoteBody = msg.quotedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !quoteBody.isEmpty {
                    lines.append("\(msg.role.displayLabel) [引用 \(annotatedSpeaker)：「\(quoteBody)」]：\(body)")
                } else {
                    lines.append("\(msg.role.displayLabel) [引用 \(annotatedSpeaker)]：\(body)")
                }
            } else {
                lines.append("\(msg.role.displayLabel)：\(body)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func matchesSelfName(_ candidate: String, selfName: String) -> Bool {
        guard !selfName.isEmpty else { return false }
        if candidate == selfName { return true }
        guard candidate.hasPrefix(selfName) else { return false }
        let nextIndex = candidate.index(candidate.startIndex, offsetBy: selfName.count)
        guard nextIndex < candidate.endIndex else { return true }
        let next = candidate[nextIndex]
        return next.isWhitespace || next == "(" || next == "（"
    }

    private static func annotateSelfMentions(in body: String, selfName: String) -> String {
        guard !selfName.isEmpty else { return body }
        var output = body
        for prefix in ["@", "＠"] {
            let needle = "\(prefix)\(selfName)"
            var searchStart = output.startIndex
            while let range = output.range(of: needle, range: searchStart..<output.endIndex) {
                let rest = output[range.upperBound...]
                if rest.hasPrefix("（我）") || rest.hasPrefix("(我)") {
                    searchStart = range.upperBound
                    continue
                }
                output.insert(contentsOf: "（我）", at: range.upperBound)
                searchStart = output.index(range.upperBound, offsetBy: 3)
            }
        }
        return output
    }

    private static func joinInlineText(_ lhs: String, _ rhs: String) -> String {
        guard let last = lhs.last, let first = rhs.first else { return lhs + rhs }
        if isCJK(last) && isCJK(first) {
            return lhs + rhs
        }
        return lhs + " " + rhs
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3400...0x4DBF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
        }
    }

    private static func matches(regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
}

private struct SendableChatImage: @unchecked Sendable {
    let image: CGImage
}
