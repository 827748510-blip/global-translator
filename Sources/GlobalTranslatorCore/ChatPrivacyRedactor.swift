import Foundation

public enum ChatSensitiveCategory: String, Codable, CaseIterable, Equatable, Sendable, Hashable {
    case phoneNumber
    case idCard
    case bankCard
    case email
    case verificationCode
    case credentialOrToken
    case passwordMention
    case wechatOrAccountID

    public var displayTitle: String {
        switch self {
        case .phoneNumber:
            return "手机号"
        case .idCard:
            return "身份证号"
        case .bankCard:
            return "银行卡号"
        case .email:
            return "邮箱"
        case .verificationCode:
            return "验证码"
        case .credentialOrToken:
            return "密钥/令牌"
        case .passwordMention:
            return "密码/口令"
        case .wechatOrAccountID:
            return "账号信息"
        }
    }
}

public struct ChatPrivacyRedactionResult: Equatable, Sendable {
    public let redactedText: String
    public let detectedCategories: [ChatSensitiveCategory]
    public let replacementCount: Int

    public var hasSensitiveContent: Bool {
        replacementCount > 0 || !detectedCategories.isEmpty
    }

    public init(
        redactedText: String,
        detectedCategories: [ChatSensitiveCategory],
        replacementCount: Int
    ) {
        self.redactedText = redactedText
        self.detectedCategories = detectedCategories
        self.replacementCount = replacementCount
    }
}

/// Deterministic on-device redactor for chat transcripts and user notes.
/// Never logs matched values. Uses stable per-category placeholders so
/// references to the same phone number or email stay coherent across turns.
public enum ChatPrivacyRedactor {
    private enum ReplacementStyle {
        case numbered(prefix: String)
        case fixedPrefix(label: String)
    }

    private struct Rule {
        let category: ChatSensitiveCategory
        let regex: NSRegularExpression
        let style: ReplacementStyle
        let capturesValueInGroup1: Bool
    }

    private static let rules: [Rule] = {
        func compile(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression {
            // Static patterns are verified by unit tests.
            try! NSRegularExpression(pattern: pattern, options: options)
        }
        return [
            Rule(
                category: .credentialOrToken,
                regex: compile(#"(?i)Bearer\s+[A-Za-z0-9._~+/=-]{8,}"#),
                style: .numbered(prefix: "密钥/令牌"),
                capturesValueInGroup1: false
            ),
            Rule(
                category: .credentialOrToken,
                regex: compile(#"(?i)(?:api[_-]?key|apikey|access[_-]?token|refresh[_-]?token|secret[_-]?key|token)\s*[:=]\s*["']?([A-Za-z0-9._~+/=-]{8,})["']?"#),
                style: .fixedPrefix(label: "密钥/令牌"),
                capturesValueInGroup1: true
            ),
            Rule(
                category: .credentialOrToken,
                regex: compile(#"\b(?:sk|ghp|gho|ghu|ghs|xoxb|xoxp|AKIA)[-_A-Za-z0-9]{12,}\b"#),
                style: .numbered(prefix: "密钥/令牌"),
                capturesValueInGroup1: false
            ),
            Rule(
                category: .passwordMention,
                regex: compile(#"(?:支付密码|登录密码|Wi-?Fi密码|wifi密码|密码|口令)\s*(?:[:：]|是|为)\s*([^\s，。,；;！？!?'"”’]{4,32})"#),
                style: .fixedPrefix(label: "密码"),
                capturesValueInGroup1: true
            ),
            Rule(
                category: .verificationCode,
                regex: compile(#"(?:验证码|校验码|动态码|短信码)[^\d]{0,8}(\d{4,8})(?!\d)"#),
                style: .fixedPrefix(label: "验证码"),
                capturesValueInGroup1: true
            ),
            Rule(
                category: .idCard,
                regex: compile(#"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)"#),
                style: .numbered(prefix: "身份证号"),
                capturesValueInGroup1: false
            ),
            Rule(
                category: .bankCard,
                regex: compile(#"(?<!\d)(?:\d{4}[ -]){3}\d{3,7}(?!\d)|(?<!\d)\d{16,19}(?!\d)"#),
                style: .numbered(prefix: "银行卡号"),
                capturesValueInGroup1: false
            ),
            Rule(
                category: .phoneNumber,
                regex: compile(#"(?<!\d)(?:\+?86[ -]?)?1[3-9]\d[ -]?\d{4}[ -]?\d{4}(?!\d)"#),
                style: .numbered(prefix: "手机号"),
                capturesValueInGroup1: false
            ),
            Rule(
                category: .email,
                regex: compile(#"(?i)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#),
                style: .numbered(prefix: "邮箱"),
                capturesValueInGroup1: false
            )
        ]
    }()

    public static func detect(_ text: String) -> [ChatSensitiveCategory] {
        redact(text).detectedCategories
    }

    public static func redact(_ text: String) -> ChatPrivacyRedactionResult {
        guard !text.isEmpty else {
            return ChatPrivacyRedactionResult(redactedText: text, detectedCategories: [], replacementCount: 0)
        }
        var current = text
        var categoryOrder: [ChatSensitiveCategory] = []
        var seenCategories = Set<ChatSensitiveCategory>()
        var placeholderTables: [ChatSensitiveCategory: [String: String]] = [:]
        var totalReplacements = 0

        for rule in rules {
            let nsString = current as NSString
            let fullRange = NSRange(location: 0, length: nsString.length)
            let matches = rule.regex.matches(in: current, options: [], range: fullRange)
            guard !matches.isEmpty else { continue }

            let mutable = NSMutableString(string: current)
            var matchedThisRule = false
            for match in matches.reversed() {
                if rule.capturesValueInGroup1, match.numberOfRanges > 1 {
                    let valueRange = match.range(at: 1)
                    guard valueRange.location != NSNotFound, valueRange.length > 0 else { continue }
                    let rawValue = nsString.substring(with: valueRange)
                    if isAlreadyPlaceholder(rawValue) { continue }
                    mutable.replaceCharacters(in: valueRange, with: "[已隐藏]")
                    matchedThisRule = true
                    totalReplacements += 1
                } else {
                    let range = match.range
                    guard range.location != NSNotFound, range.length > 0 else { continue }
                    let rawValue = nsString.substring(with: range)
                    if isAlreadyPlaceholder(rawValue) { continue }
                    if rule.category == .bankCard && !looksLikeBankCardDigits(rawValue) {
                        continue
                    }
                    let normalizedKey = normalizedLookupKey(rawValue, category: rule.category)
                    let replacement: String
                    switch rule.style {
                    case .numbered(let prefix):
                        var table = placeholderTables[rule.category] ?? [:]
                        if let existing = table[normalizedKey] {
                            replacement = existing
                        } else {
                            let nextIndex = table.count + 1
                            let token = "[\(prefix)\(nextIndex)]"
                            table[normalizedKey] = token
                            placeholderTables[rule.category] = table
                            replacement = token
                        }
                    case .fixedPrefix(let label):
                        replacement = "[\(label)已隐藏]"
                    }
                    mutable.replaceCharacters(in: range, with: replacement)
                    matchedThisRule = true
                    totalReplacements += 1
                }
            }
            if matchedThisRule {
                current = mutable as String
                if seenCategories.insert(rule.category).inserted {
                    categoryOrder.append(rule.category)
                }
            }
        }

        return ChatPrivacyRedactionResult(
            redactedText: current,
            detectedCategories: categoryOrder,
            replacementCount: totalReplacements
        )
    }

    private static func isAlreadyPlaceholder(_ value: String) -> Bool {
        value.hasPrefix("[") && value.hasSuffix("]") && value.contains("已隐藏")
    }

    private static func normalizedLookupKey(_ raw: String, category: ChatSensitiveCategory) -> String {
        switch category {
        case .phoneNumber, .bankCard:
            let digits = raw.filter(\.isNumber)
            if category == .phoneNumber && digits.count == 13 && digits.hasPrefix("86") {
                return String(digits.dropFirst(2))
            }
            return digits
        case .email, .idCard:
            return raw.lowercased()
        default:
            return raw
        }
    }

    private static func looksLikeBankCardDigits(_ raw: String) -> Bool {
        let digits = raw.filter(\.isNumber)
        return (16...19).contains(digits.count)
    }
}
