import Foundation

public struct AppConfiguration: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var autoTranslateEnabled: Bool
    public var backend: BackendKind
    /// Retired legacy setting. Retained as a property for backwards-compatible
    /// decoding and source compatibility, but always forced to `false`.
    public var visionFallbackEnabled: Bool {
        get { false }
        set { _ = newValue }
    }
    public var localBaseURL: URL
    public var localModel: String
    /// Cloud model id persisted in config.json. The API key itself is never stored here.
    public var deepSeekModel: String
    /// Non-secret UI flag: a DeepSeek key was saved (or later seen on a real API read).
    /// Settings must not call Keychain `read()` just to show 「已配置 · 钥匙串保存」.
    public var deepSeekAPIKeyConfigured: Bool
    public var translatedBundleIDs: [String]
    /// 划选文字后弹出译文。默认开启，与窗口覆盖层、扩展桥独立。
    public var selectionTranslateEnabled: Bool
    /// Chrome 视频字幕叠中文。默认关闭；与滑词翻译并列，仅用户打开后才跑。
    public var videoTranslateEnabled: Bool
    /// Last 优化提示词 scene. Default is workplace/social polish.
    public var promptOptimizeMode: PromptOptimizeMode
    /// Global hotkey that starts region-select screenshot translate.
    public var screenshotTranslateHotkey: KeyboardShortcutSpec
    /// Copy screenshot-translate result automatically. Default off.
    public var autoCopyScreenshotTranslation: Bool
    /// Save the captured region as a PNG file after a screenshot translate. Default off.
    public var saveScreenshotImage: Bool
    /// Copy the captured region image to the clipboard after a screenshot translate. Default off.
    public var copyScreenshotImage: Bool
    /// Directory that receives saved screenshot PNGs. Shown in Settings; user-editable.
    public var screenshotSaveDirectory: String
    /// Whether the user dismissed or acted on the GitHub Star prompt banner.
    public var githubStarPromptDismissed: Bool

    public init(
        autoTranslateEnabled: Bool = false,
        backend: BackendKind = .deepSeekCloud,
        visionFallbackEnabled: Bool = false,
        localBaseURL: URL = Self.defaultLocalBaseURL,
        localModel: String = "",
        deepSeekModel: String = Self.defaultDeepSeekModel,
        deepSeekAPIKeyConfigured: Bool = false,
        translatedBundleIDs: [String] = [],
        selectionTranslateEnabled: Bool = true,
        videoTranslateEnabled: Bool = false,
        promptOptimizeMode: PromptOptimizeMode = .communicationPolish,
        screenshotTranslateHotkey: KeyboardShortcutSpec = .screenshotTranslateDefault,
        autoCopyScreenshotTranslation: Bool = false,
        saveScreenshotImage: Bool = false,
        copyScreenshotImage: Bool = false,
        screenshotSaveDirectory: String = Self.defaultScreenshotSaveDirectory,
        githubStarPromptDismissed: Bool = false,
        schemaVersion: Int = Self.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion > 0 ? schemaVersion : Self.currentSchemaVersion
        self.autoTranslateEnabled = autoTranslateEnabled
        self.backend = backend
        _ = visionFallbackEnabled
        self.localBaseURL = localBaseURL
        self.localModel = localModel
        self.deepSeekModel = Self.resolvedDeepSeekModel(deepSeekModel)
        self.deepSeekAPIKeyConfigured = deepSeekAPIKeyConfigured
        self.translatedBundleIDs = translatedBundleIDs
        self.selectionTranslateEnabled = selectionTranslateEnabled
        self.videoTranslateEnabled = videoTranslateEnabled
        self.promptOptimizeMode = promptOptimizeMode
        self.screenshotTranslateHotkey = screenshotTranslateHotkey.isValid
            ? screenshotTranslateHotkey
            : .screenshotTranslateDefault
        self.autoCopyScreenshotTranslation = autoCopyScreenshotTranslation
        self.saveScreenshotImage = saveScreenshotImage
        self.copyScreenshotImage = copyScreenshotImage
        self.screenshotSaveDirectory = Self.normalizedScreenshotSaveDirectory(screenshotSaveDirectory)
        self.githubStarPromptDismissed = githubStarPromptDismissed
    }

    public static let defaultLocalBaseURL = URL(string: "http://127.0.0.1:11434/v1")!
    /// This build supports exactly one DeepSeek model. The official API still
    /// exposes deepseek-v4-pro, but the app intentionally does not offer or
    /// request it; all persisted IDs and API model lists are normalized here.
    public static let defaultDeepSeekModel = "deepseek-flash"
    public static let supportedDeepSeekModels = [defaultDeepSeekModel]

    /// 截图翻译的默认保存目录（「图片」下的独立子目录）。用户可在设置里改。
    public static var defaultScreenshotSaveDirectory: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/Global Translator 截图", isDirectory: true)
            .path
    }

    public static func normalizedScreenshotSaveDirectory(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultScreenshotSaveDirectory }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
    }

    public static func isSupportedDeepSeekModel(_ model: String) -> Bool {
        supportedDeepSeekModels.contains(model)
    }

    /// Retired IDs, deepseek-v4-pro, and any future/unknown ID are collapsed to
    /// deepseek-flash so this build cannot select an unsupported model.
    public static func resolvedDeepSeekModel(_ model: String) -> String {
        _ = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return defaultDeepSeekModel
    }

    public static func preferredDeepSeekModel(current: String, available: [String]) -> String {
        _ = current
        _ = available
        return defaultDeepSeekModel
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case autoTranslateEnabled
        case backend
        case visionFallbackEnabled
        case localBaseURL
        case localModel
        case deepSeekModel
        case deepSeekAPIKeyConfigured
        case translatedBundleIDs
        case selectionTranslateEnabled
        case videoTranslateEnabled
        case promptOptimizeMode
        case screenshotTranslateHotkey
        case autoCopyScreenshotTranslation
        case saveScreenshotImage
        case copyScreenshotImage
        case screenshotSaveDirectory
        case githubStarPromptDismissed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion),
           decodedVersion > 0 {
            schemaVersion = decodedVersion
        } else {
            schemaVersion = Self.currentSchemaVersion
        }
        autoTranslateEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoTranslateEnabled) ?? false
        if let rawBackend = try container.decodeIfPresent(String.self, forKey: .backend) {
            backend = BackendKind(rawValue: rawBackend) ?? .deepSeekCloud
        } else {
            backend = .deepSeekCloud
        }
        _ = try container.decodeIfPresent(Bool.self, forKey: .visionFallbackEnabled)
        localBaseURL = try container.decodeIfPresent(URL.self, forKey: .localBaseURL) ?? Self.defaultLocalBaseURL
        localModel = try container.decodeIfPresent(String.self, forKey: .localModel) ?? ""
        deepSeekModel = Self.resolvedDeepSeekModel(try container.decodeIfPresent(String.self, forKey: .deepSeekModel) ?? "")
        deepSeekAPIKeyConfigured = try container.decodeIfPresent(Bool.self, forKey: .deepSeekAPIKeyConfigured) ?? false
        // Legacy `excludedBundleIDs` was a deny list and must never be
        // reinterpreted as the translation allow list: missing field means
        // "translate nothing" until the user picks applications.
        translatedBundleIDs = try container.decodeIfPresent([String].self, forKey: .translatedBundleIDs) ?? []
        selectionTranslateEnabled = try container.decodeIfPresent(Bool.self, forKey: .selectionTranslateEnabled) ?? true
        videoTranslateEnabled = try container.decodeIfPresent(Bool.self, forKey: .videoTranslateEnabled) ?? false
        if let rawOptimizeMode = try container.decodeIfPresent(String.self, forKey: .promptOptimizeMode) {
            promptOptimizeMode = PromptOptimizeMode.migrating(from: rawOptimizeMode)
        } else {
            promptOptimizeMode = .communicationPolish
        }
        if let hotkey = try container.decodeIfPresent(KeyboardShortcutSpec.self, forKey: .screenshotTranslateHotkey),
           hotkey.isValid {
            screenshotTranslateHotkey = hotkey
        } else {
            screenshotTranslateHotkey = .screenshotTranslateDefault
        }
        autoCopyScreenshotTranslation = try container.decodeIfPresent(Bool.self, forKey: .autoCopyScreenshotTranslation) ?? false
        saveScreenshotImage = try container.decodeIfPresent(Bool.self, forKey: .saveScreenshotImage) ?? false
        copyScreenshotImage = try container.decodeIfPresent(Bool.self, forKey: .copyScreenshotImage) ?? false
        let savedDirectory = try container.decodeIfPresent(String.self, forKey: .screenshotSaveDirectory) ?? Self.defaultScreenshotSaveDirectory
        screenshotSaveDirectory = Self.normalizedScreenshotSaveDirectory(savedDirectory)
        githubStarPromptDismissed = try container.decodeIfPresent(Bool.self, forKey: .githubStarPromptDismissed) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(autoTranslateEnabled, forKey: .autoTranslateEnabled)
        try container.encode(backend, forKey: .backend)
        try container.encode(false, forKey: .visionFallbackEnabled)
        try container.encode(localBaseURL, forKey: .localBaseURL)
        try container.encode(localModel, forKey: .localModel)
        try container.encode(deepSeekModel, forKey: .deepSeekModel)
        try container.encode(deepSeekAPIKeyConfigured, forKey: .deepSeekAPIKeyConfigured)
        try container.encode(translatedBundleIDs, forKey: .translatedBundleIDs)
        try container.encode(selectionTranslateEnabled, forKey: .selectionTranslateEnabled)
        try container.encode(videoTranslateEnabled, forKey: .videoTranslateEnabled)
        try container.encode(promptOptimizeMode, forKey: .promptOptimizeMode)
        try container.encode(screenshotTranslateHotkey, forKey: .screenshotTranslateHotkey)
        try container.encode(autoCopyScreenshotTranslation, forKey: .autoCopyScreenshotTranslation)
        try container.encode(saveScreenshotImage, forKey: .saveScreenshotImage)
        try container.encode(copyScreenshotImage, forKey: .copyScreenshotImage)
        try container.encode(screenshotSaveDirectory, forKey: .screenshotSaveDirectory)
        try container.encode(githubStarPromptDismissed, forKey: .githubStarPromptDismissed)
    }
}
