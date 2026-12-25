import Foundation
import Testing
@testable import GlobalTranslatorUI
import GlobalTranslatorCore
import GlobalTranslatorCapture

@MainActor
private final class SpyActions: SettingsActions {
    struct StubError: Error, Equatable, LocalizedError, UISafeError {
        let message: String
        var errorDescription: String? { message }
        var uiSafeDescription: String { message }
    }

    var automaticValues: [Bool] = []
    var selectionTranslateValues: [Bool] = []
    var videoTranslateValues: [Bool] = []
    var promptOptimizeModes: [PromptOptimizeMode] = []
    var autoCopyScreenshotValues: [Bool] = []
    var saveScreenshotImageValues: [Bool] = []
    var copyScreenshotImageValues: [Bool] = []
    var chooseScreenshotSaveDirectoryCount = 0
    var openScreenshotSaveDirectoryCount = 0
    var resetScreenshotSaveDirectoryCount = 0
    var screenshotHotkeys: [KeyboardShortcutSpec] = []
    var beginHotkeyRecordingCount = 0
    var cancelHotkeyRecordingCount = 0
    var selectedBackends: [BackendKind] = []
    var savedKeyDrafts: [String] = []
    var deleteKeyCallCount = 0
    var localConfigurations: [(baseURL: String, model: String)] = []
    var deepSeekModels: [String] = []
    var testConnectionCallCount = 0
    var permissionRequests: [PermissionKind] = []
    var openedSystemSettings: [PermissionKind] = []
    var addExclusionCallCount = 0
    var removedExclusions: [String] = []
    var clearCacheCallCount = 0
    var openLogsCallCount = 0
    var openGitHubRepositoryCallCount = 0
    var dismissGitHubStarPromptCallCount = 0
    var quitCallCount = 0
    var modalDialogTransitions: [Bool] = []

    var saveKeyError: Error?
    var deleteKeyError: Error?
    var testConnectionError: Error?
    var clearCacheError: Error?
    var health = BackendHealth(status: .healthy, message: "连接正常", availableModels: ["deepseek-flash"])
    var onBeforeSaveKey: (() async -> Void)?
    var onBeforeDeleteKey: (() async -> Void)?
    var onBeforeTestConnection: (() async -> Void)?
    var onBeforeClearCache: (() async -> Void)?

    func setAutomaticTranslation(_ enabled: Bool) {
        automaticValues.append(enabled)
    }

    func setSelectionTranslate(_ enabled: Bool) {
        selectionTranslateValues.append(enabled)
    }

    func setVideoTranslate(_ enabled: Bool) {
        videoTranslateValues.append(enabled)
    }

    func setPromptOptimizeMode(_ mode: PromptOptimizeMode) {
        promptOptimizeModes.append(mode)
    }

    func setAutoCopyScreenshotTranslation(_ enabled: Bool) {
        autoCopyScreenshotValues.append(enabled)
    }

    func setSaveScreenshotImage(_ enabled: Bool) {
        saveScreenshotImageValues.append(enabled)
    }

    func setCopyScreenshotImage(_ enabled: Bool) {
        copyScreenshotImageValues.append(enabled)
    }

    func chooseScreenshotSaveDirectory() {
        chooseScreenshotSaveDirectoryCount += 1
    }

    func openScreenshotSaveDirectory() {
        openScreenshotSaveDirectoryCount += 1
    }

    func resetScreenshotSaveDirectory() {
        resetScreenshotSaveDirectoryCount += 1
    }

    func setScreenshotTranslateHotkey(_ spec: KeyboardShortcutSpec) {
        screenshotHotkeys.append(spec)
    }

    func beginScreenshotHotkeyRecording() {
        beginHotkeyRecordingCount += 1
    }

    func cancelScreenshotHotkeyRecording() {
        cancelHotkeyRecordingCount += 1
    }

    func selectBackend(_ kind: BackendKind) {
        selectedBackends.append(kind)
    }

    func saveAPIKey(_ draft: String) async throws {
        await onBeforeSaveKey?()
        if let saveKeyError { throw saveKeyError }
        savedKeyDrafts.append(draft)
    }

    func deleteAPIKey() async throws {
        await onBeforeDeleteKey?()
        if let deleteKeyError { throw deleteKeyError }
        deleteKeyCallCount += 1
    }

    func testConnection() async throws -> BackendHealth {
        await onBeforeTestConnection?()
        if let testConnectionError { throw testConnectionError }
        testConnectionCallCount += 1
        return health
    }

    func setLocalConfiguration(baseURL: String, model: String) {
        localConfigurations.append((baseURL, model))
    }

    func setDeepSeekModel(_ model: String) {
        deepSeekModels.append(model)
    }

    func requestPermission(_ kind: PermissionKind) {
        permissionRequests.append(kind)
    }
    var permissionRefreshCount = 0
    func refreshPermissions() { permissionRefreshCount += 1 }

    func openSystemSettings(_ kind: PermissionKind) {
        openedSystemSettings.append(kind)
    }

    var chooseApplicationsCallCount = 0
    func chooseTranslatedApplications() { chooseApplicationsCallCount += 1 }

    func addCurrentAppTranslation() {
        addExclusionCallCount += 1
    }

    func removeTranslationApplication(bundleIdentifier: String) {
        removedExclusions.append(bundleIdentifier)
    }

    func clearCache() async throws {
        await onBeforeClearCache?()
        if let clearCacheError { throw clearCacheError }
        clearCacheCallCount += 1
    }

    func openLogs() {
        openLogsCallCount += 1
    }

    func openGitHubRepository() {
        openGitHubRepositoryCallCount += 1
    }

    func dismissGitHubStarPrompt() {
        dismissGitHubStarPromptCallCount += 1
    }

    func quit() {
        quitCallCount += 1
    }

    func setModalDialogPresented(_ presented: Bool) {
        modalDialogTransitions.append(presented)
    }
}

@MainActor
struct SettingsViewModelTests {
    private func makeViewModel(
        keyConfigured: Bool = false,
        backend: BackendKind = .deepSeekCloud
    ) -> (SettingsViewModel, SpyActions) {
        let actions = SpyActions()
        let viewModel = SettingsViewModel(actions: actions)
        viewModel.keyConfigured = keyConfigured
        viewModel.selectedBackend = backend
        return (viewModel, actions)
    }

    @Test
    func keyDraftStartsEmptyAndIsNeverPrefilledFromStoredKey() {
        let (viewModel, _) = makeViewModel(keyConfigured: true)
        #expect(viewModel.keyDraft == "")
        #expect(viewModel.keyConfigured)
        // Reloading configuration state must not rehydrate the draft.
        viewModel.keyConfigured = true
        #expect(viewModel.keyDraft == "")
    }

    @Test
    func saveKeyForwardsTrimmedDraftAndClearsDraftOnSuccess() async {
        let (viewModel, actions) = makeViewModel()
        viewModel.keyDraft = "  sk-test-secret  "
        #expect(viewModel.canSaveKey)
        await viewModel.saveKey()
        #expect(actions.savedKeyDrafts == ["sk-test-secret"])
        #expect(viewModel.keyDraft == "")
        #expect(viewModel.keyConfigured)
        #expect(viewModel.keyOperation == .idle)
    }

    @Test
    func saveKeyFailureKeepsDraftAndSurfacesError() async {
        let (viewModel, actions) = makeViewModel()
        viewModel.keyDraft = "sk-bad"
        actions.saveKeyError = SpyActions.StubError(message: "存储失败")
        await viewModel.saveKey()
        #expect(actions.savedKeyDrafts.isEmpty)
        #expect(viewModel.keyDraft == "sk-bad")
        #expect(!viewModel.keyConfigured)
        #expect(viewModel.keyOperation == .failure("存储失败"))
    }

    @Test
    func saveKeyIsDisabledForEmptyOrWhitespaceDraftAndWhileInProgress() {
        let (viewModel, _) = makeViewModel()
        viewModel.keyDraft = ""
        #expect(!viewModel.canSaveKey)
        viewModel.keyDraft = "   "
        #expect(!viewModel.canSaveKey)
        viewModel.keyDraft = "sk-live"
        viewModel.keyOperation = .inProgress
        #expect(!viewModel.canSaveKey)
    }

    @Test
    func deleteKeyRequiresConfirmationAndForwardsOnlyAfterConfirm() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.requestDeleteKey()
        #expect(viewModel.isDeleteKeyConfirmationPresented)
        #expect(actions.deleteKeyCallCount == 0)
        await viewModel.confirmDeleteKey()
        #expect(actions.deleteKeyCallCount == 1)
        #expect(!viewModel.isDeleteKeyConfirmationPresented)
        #expect(!viewModel.keyConfigured)
        #expect(viewModel.keyDraft == "")
    }

    @Test
    func cancelDeleteKeyKeepsConfiguration() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.requestDeleteKey()
        viewModel.cancelDeleteKey()
        #expect(!viewModel.isDeleteKeyConfirmationPresented)
        #expect(actions.deleteKeyCallCount == 0)
        #expect(viewModel.keyConfigured)
    }

    @Test
    func automaticToggleForwardsWhenGatePassesAndOffAlwaysWorks() {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.permissionSnapshot = PermissionSnapshot(
            accessibilityTrusted: false,
            screenCaptureAuthorized: true,
            secureInputEnabled: false,
            sessionLocked: false
        )
        viewModel.backendReady = true
        #expect(viewModel.canEnableAutomaticTranslation)
        viewModel.setAutomaticTranslation(true)
        // Enters verifying state without optimistically flashing enabled to true.
        #expect(viewModel.isVerifyingAutomaticTranslation)
        #expect(!viewModel.isAutomaticTranslationEnabled)
        // Duplicate enable during verification is ignored.
        viewModel.setAutomaticTranslation(true)
        #expect(actions.automaticValues == [true])
        // Integration layer confirms verification succeeded.
        viewModel.isVerifyingAutomaticTranslation = false
        viewModel.isAutomaticTranslationEnabled = true
        // OFF must remain possible even when the gate no longer passes.
        viewModel.backendReady = false
        viewModel.permissionSnapshot = PermissionSnapshot(
            accessibilityTrusted: false,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        )
        #expect(!viewModel.canEnableAutomaticTranslation)
        viewModel.setAutomaticTranslation(false)
        #expect(!viewModel.isAutomaticTranslationEnabled)
        #expect(!viewModel.isVerifyingAutomaticTranslation)
        #expect(actions.automaticValues == [true, false])
    }

    @Test
    func selectionTranslateToggleForwardsAndDefaultsOn() {
        let (viewModel, actions) = makeViewModel()
        #expect(viewModel.isSelectionTranslateEnabled)
        viewModel.setSelectionTranslate(false)
        #expect(!viewModel.isSelectionTranslateEnabled)
        #expect(actions.selectionTranslateValues == [false])
        viewModel.setSelectionTranslate(true)
        #expect(viewModel.isSelectionTranslateEnabled)
        #expect(actions.selectionTranslateValues == [false, true])
        viewModel.setSelectionTranslate(true)
        #expect(actions.selectionTranslateValues == [false, true])
    }

    @Test
    func videoTranslateToggleDefaultsOffAndForwards() {
        let (viewModel, actions) = makeViewModel()
        #expect(!viewModel.isVideoTranslateEnabled)
        viewModel.setVideoTranslate(true)
        #expect(viewModel.isVideoTranslateEnabled)
        #expect(actions.videoTranslateValues == [true])
        viewModel.setVideoTranslate(false)
        #expect(!viewModel.isVideoTranslateEnabled)
        #expect(actions.videoTranslateValues == [true, false])
        viewModel.setVideoTranslate(false)
        #expect(actions.videoTranslateValues == [true, false])
    }

    @Test
    func screenshotAutoCopyDefaultsOffAndForwards() {
        let (viewModel, actions) = makeViewModel()
        #expect(!viewModel.autoCopyScreenshotTranslation)
        #expect(viewModel.screenshotTranslateHotkey == .screenshotTranslateDefault)
        viewModel.setAutoCopyScreenshotTranslation(true)
        #expect(viewModel.autoCopyScreenshotTranslation)
        #expect(actions.autoCopyScreenshotValues == [true])
        viewModel.setAutoCopyScreenshotTranslation(true)
        #expect(actions.autoCopyScreenshotValues == [true])
        viewModel.setAutoCopyScreenshotTranslation(false)
        #expect(!viewModel.autoCopyScreenshotTranslation)
        #expect(actions.autoCopyScreenshotValues == [true, false])
    }

    @Test
    func screenshotSaveAndCopyTogglesForwardAndDefaultDirectory() {
        let (viewModel, actions) = makeViewModel()
        #expect(!viewModel.saveScreenshotImage)
        #expect(!viewModel.copyScreenshotImage)
        #expect(!viewModel.screenshotSaveDirectory.isEmpty)
        viewModel.setSaveScreenshotImage(true)
        #expect(viewModel.saveScreenshotImage)
        #expect(actions.saveScreenshotImageValues == [true])
        viewModel.setCopyScreenshotImage(true)
        #expect(viewModel.copyScreenshotImage)
        #expect(actions.copyScreenshotImageValues == [true])
        viewModel.chooseScreenshotSaveDirectory()
        #expect(actions.chooseScreenshotSaveDirectoryCount == 1)
        #expect(viewModel.isUsingDefaultScreenshotSaveDirectory)
        viewModel.screenshotSaveDirectory = "/tmp/custom-shots"
        #expect(!viewModel.isUsingDefaultScreenshotSaveDirectory)
        viewModel.openScreenshotSaveDirectory()
        #expect(actions.openScreenshotSaveDirectoryCount == 1)
        viewModel.resetScreenshotSaveDirectory()
        #expect(actions.resetScreenshotSaveDirectoryCount == 1)
        viewModel.screenshotSaveDirectory = AppConfiguration.defaultScreenshotSaveDirectory
        #expect(viewModel.isUsingDefaultScreenshotSaveDirectory)
    }

    @Test
    func screenshotHotkeyRecordingAndConflictSurface() {
        let (viewModel, actions) = makeViewModel()
        viewModel.beginRecordingScreenshotHotkey()
        #expect(viewModel.isRecordingScreenshotHotkey)
        #expect(actions.beginHotkeyRecordingCount == 1)
        viewModel.cancelRecordingScreenshotHotkey()
        #expect(!viewModel.isRecordingScreenshotHotkey)
        #expect(actions.cancelHotkeyRecordingCount == 1)
        let conflicting = KeyboardShortcutSpec(
            keyCode: KeyboardShortcutSpec.KeyCode.four,
            shift: true,
            command: true
        )
        viewModel.setScreenshotTranslateHotkey(conflicting)
        #expect(viewModel.screenshotTranslateHotkey == conflicting)
        #expect(viewModel.screenshotHotkeyConflictMessage == KeyboardShortcutSupport.systemScreenshotConflictCopy)
        #expect(actions.screenshotHotkeys == [conflicting])
        #expect(!viewModel.isRecordingScreenshotHotkey)
    }

    @Test
    func promptOptimizeModeDefaultsToCommunicationPolishAndForwards() {
        let (viewModel, actions) = makeViewModel()
        #expect(viewModel.promptOptimizeMode == .communicationPolish)
        viewModel.setPromptOptimizeMode(.taskInstruction)
        #expect(viewModel.promptOptimizeMode == .taskInstruction)
        #expect(actions.promptOptimizeModes == [.taskInstruction])
        viewModel.setPromptOptimizeMode(.taskInstruction)
        #expect(actions.promptOptimizeModes == [.taskInstruction])
        viewModel.setPromptOptimizeMode(.wordingFix)
        #expect(viewModel.promptOptimizeMode == .wordingFix)
        #expect(actions.promptOptimizeModes == [.taskInstruction, .wordingFix])
    }

    @Test
    func invalidEnableAttemptDoesNotFlipStateOrCallActions() {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.backendReady = true
        // Missing capture permission must not block the master switch:
        // the extension bridge does not need AX or Screen Recording.
        #expect(viewModel.canEnableAutomaticTranslation)
        viewModel.setAutomaticTranslation(true)
        #expect(viewModel.isVerifyingAutomaticTranslation)
        #expect(!viewModel.isAutomaticTranslationEnabled)
        #expect(actions.automaticValues == [true])
        // Turning OFF during verification cancels the pending enable.
        viewModel.setAutomaticTranslation(false)
        #expect(!viewModel.isVerifyingAutomaticTranslation)
        #expect(!viewModel.isAutomaticTranslationEnabled)
        // Backend not ready: still refused, even with capture permission.
        viewModel.permissionSnapshot = PermissionSnapshot(
            accessibilityTrusted: true,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        )
        viewModel.backendReady = false
        #expect(!viewModel.canEnableAutomaticTranslation)
        viewModel.setAutomaticTranslation(true)
        #expect(!viewModel.isAutomaticTranslationEnabled)
        #expect(actions.automaticValues == [true, false])
        #expect(viewModel.healthMessage == "云端后端未就绪，请保存密钥或测试连接")
    }

    @Test
    func disabledAutomaticTranslationExposesVisibleBlockingReason() {
        let (viewModel, _) = makeViewModel()
        viewModel.permissionSnapshot = .allGranted
        viewModel.keyConfigured = false

        #expect(viewModel.visibleAutomaticEnableBlockedReason == "请先配置 API Key")

        viewModel.isAutomaticTranslationEnabled = true
        #expect(viewModel.visibleAutomaticEnableBlockedReason == nil)
    }

    @Test
    func cloudGateRequiresConfiguredKey() {
        let (viewModel, _) = makeViewModel(keyConfigured: false)
        viewModel.permissionSnapshot = PermissionSnapshot(
            accessibilityTrusted: true,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        )
        viewModel.backendReady = true
        #expect(!viewModel.canEnableAutomaticTranslation)
        viewModel.setAutomaticTranslation(true)
        #expect(viewModel.healthMessage == "请先配置 API Key")
    }

    @Test
    func localGateRequiresLoopbackURLModelAndReadiness() {
        let (viewModel, _) = makeViewModel(backend: .local)
        viewModel.permissionSnapshot = PermissionSnapshot(
            accessibilityTrusted: true,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        )
        viewModel.backendReady = true
        viewModel.localBaseURL = "http://127.0.0.1:11434/v1"
        viewModel.localModel = "qwen3:8b"
        #expect(viewModel.canEnableAutomaticTranslation)
        // Non-loopback hosts are rejected even though they are valid URLs.
        viewModel.localBaseURL = "https://example.com/v1"
        #expect(!viewModel.canEnableAutomaticTranslation)
        viewModel.localBaseURL = "http://localhost:11434/v1"
        #expect(viewModel.canEnableAutomaticTranslation)
        viewModel.localModel = "  "
        #expect(!viewModel.canEnableAutomaticTranslation)
        viewModel.localModel = "qwen3:8b"
        viewModel.backendReady = false
        #expect(!viewModel.canEnableAutomaticTranslation)
    }

    @Test
    func backendSelectionForwardsAndResetsReadinessAndConnectionState() {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.backendReady = true
        viewModel.connectionTest = .healthy("连接正常")
        viewModel.selectBackend(.local)
        #expect(actions.selectedBackends == [.local])
        #expect(viewModel.selectedBackend == .local)
        #expect(!viewModel.backendReady)
        #expect(viewModel.connectionTest == .idle)
        #expect(viewModel.keyConfigured)
        #expect(!viewModel.showsKeyEntry)
    }

    @Test
    func committingLocalConfigurationResetsReadiness() {
        let (viewModel, actions) = makeViewModel(backend: .local)
        viewModel.backendReady = true
        viewModel.localBaseURL = "http://127.0.0.1:11434/v1"
        viewModel.localModel = "qwen3:8b"
        viewModel.commitLocalConfiguration()
        #expect(actions.localConfigurations.count == 1)
        #expect(!viewModel.backendReady)
    }

    @Test
    func successfulKeySaveMarksCloudBackendReady() async {
        let (viewModel, _) = makeViewModel()
        viewModel.keyDraft = "sk-live"
        await viewModel.saveKey()
        #expect(viewModel.backendReady)
    }

    @Test
    func deleteKeyClearsReadiness() async {
        let (viewModel, _) = makeViewModel(keyConfigured: true)
        viewModel.backendReady = true
        viewModel.requestDeleteKey()
        await viewModel.confirmDeleteKey()
        #expect(!viewModel.backendReady)
    }

    @Test
    func overlayAndBridgeTargetLanguageStaysSimplifiedChinese() {
        let viewModel = SettingsViewModel(actions: SpyActions())
        #expect(viewModel.targetLanguageDisplayName == "简体中文")
    }

    @Test
    func testConnectionAllowsDeepSeekWithoutConfiguredFlagAndRequiresURLForLocal() {
        let (cloudWithoutKey, _) = makeViewModel(keyConfigured: false, backend: .deepSeekCloud)
        #expect(cloudWithoutKey.canTestConnection)
        let (cloudWithKey, _) = makeViewModel(keyConfigured: true, backend: .deepSeekCloud)
        #expect(cloudWithKey.canTestConnection)
        let (localEmpty, _) = makeViewModel(backend: .local)
        localEmpty.localBaseURL = ""
        #expect(!localEmpty.canTestConnection)
        localEmpty.localBaseURL = "http://127.0.0.1:11434/v1"
        #expect(localEmpty.canTestConnection)
    }

    @Test
    func testConnectionWithoutConfiguredFlagStillRunsHealthCheck() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: false, backend: .deepSeekCloud)
        actions.health = BackendHealth(
            status: .healthy,
            message: "连接正常",
            availableModels: ["deepseek-flash"]
        )
        await viewModel.testConnection()
        #expect(actions.testConnectionCallCount == 1)
        #expect(viewModel.connectionTest == .healthy("连接正常"))
        #expect(viewModel.backendReady)
        #expect(viewModel.availableModels == ["deepseek-flash"])
    }

    @Test
    func successfulConnectionTestUpdatesModelsAndHealth() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        actions.health = BackendHealth(status: .healthy, message: "连接正常", availableModels: ["deepseek-flash"])
        await viewModel.testConnection()
        #expect(actions.testConnectionCallCount == 1)
        #expect(viewModel.connectionTest == .healthy("连接正常"))
        #expect(viewModel.availableModels == ["deepseek-flash"])
        #expect(viewModel.healthMessage == "连接正常")
        #expect(viewModel.backendReady)
    }

    @Test(arguments: [BackendHealthStatus.healthy, .invalidConfiguration, .modelUnavailable, .unavailable])
    func localConnectionTestKeepsDiscoveredModels(status: BackendHealthStatus) async {
        let (viewModel, actions) = makeViewModel(backend: .local)
        viewModel.localBaseURL = "http://127.0.0.1:11434/v1"
        viewModel.localModel = status == .invalidConfiguration ? "" : "removed-model"
        viewModel.availableModels = ["stale-model"]
        let models = ["qwen3:8b", "llama3.2:latest"]
        actions.health = BackendHealth(status: status, message: "local health", availableModels: models)

        await viewModel.testConnection()

        #expect(viewModel.availableModels == models)
        #expect(viewModel.backendReady == (status == .healthy))
        #expect(actions.deepSeekModels.isEmpty)
        #expect(viewModel.localModel == (status == .invalidConfiguration ? "" : "removed-model"))
        if status != .healthy {
            #expect(viewModel.connectionTest == .failed(status.uiSafeFailureMessage))
        }
        viewModel.localModel = "qwen3:8b"
        viewModel.commitLocalConfiguration()
        #expect(actions.localConfigurations.last?.model == "qwen3:8b")
        #expect(viewModel.backendReady == (status == .healthy))
    }

    @Test
    func changingLocalURLOrUnvalidatedModelResetsReadiness() async {
        let (viewModel, actions) = makeViewModel(backend: .local)
        viewModel.localBaseURL = "http://127.0.0.1:11434/v1"
        actions.health = BackendHealth(status: .healthy, message: "ok", availableModels: ["qwen3:8b", "llama3.2:latest"])
        await viewModel.testConnection()
        #expect(viewModel.backendReady)

        // Switching to another model returned by the validated endpoint preserves readiness.
        viewModel.localModel = "llama3.2:latest"
        viewModel.commitLocalConfiguration()
        #expect(viewModel.backendReady)
        #expect(viewModel.actionFeedbackMessage == "已切换本地模型")

        // Changing baseURL invalidates prior validation.
        viewModel.localBaseURL = "http://127.0.0.1:11435/v1"
        viewModel.commitLocalConfiguration()
        #expect(!viewModel.backendReady)
    }

    @Test
    func settingsTabsAndActionFeedbackWorkAsExpected() {
        let (viewModel, _) = makeViewModel()
        #expect(viewModel.selectedTab == .translation)
        #expect(SettingsTab.allCases.map(\.title) == ["翻译", "后端", "高级"])
        viewModel.selectedTab = .backend
        #expect(viewModel.selectedTab == .backend)
        viewModel.showActionFeedback("已保存测试")
        #expect(viewModel.actionFeedbackMessage == "已保存测试")
    }

    @Test(arguments: [BackendHealthStatus.healthy, .modelUnavailable, .invalidConfiguration])
    func cloudConnectionTestFiltersNonFlashModels(status: BackendHealthStatus) async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        actions.health = BackendHealth(
            status: status, message: "cloud health",
            availableModels: ["qwen3:8b", "deepseek-v4-pro", "deepseek-flash", "llama3.2:latest"]
        )

        await viewModel.testConnection()

        #expect(viewModel.availableModels == ["deepseek-flash"])
        #expect(viewModel.backendReady == (status != .invalidConfiguration))
    }

    @Test
    func failedConnectionTestSurfacesErrorState() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        actions.testConnectionError = SpyActions.StubError(message: "无法连接")
        await viewModel.testConnection()
        #expect(viewModel.connectionTest == .failed("无法连接"))
        #expect(viewModel.healthMessage == "无法连接")
        #expect(!viewModel.backendReady)
    }

    @Test
    func nonHealthyConnectionStatusesBecomeFailedWithSafeChineseText() async {
        let cases: [(BackendHealthStatus, String)] = [
            (.invalidCredentials, "凭证无效，请检查 API Key 后重试"),
            (.invalidConfiguration, "配置无效，请检查后端设置"),
            (.unavailable, "服务暂不可用，请稍后重试"),
        ]
        for (status, expected) in cases {
            let (viewModel, actions) = makeViewModel(keyConfigured: true)
            viewModel.backendReady = true
            viewModel.availableModels = ["previous"]
            // Raw backend messages may contain internal detail; they must
            // never be shown for failure statuses.
            actions.health = BackendHealth(
                status: status,
                message: "upstream 401 Authorization: sk-secret-detail",
                availableModels: ["deepseek-flash"]
            )
            await viewModel.testConnection()
            #expect(viewModel.connectionTest == .failed(expected))
            #expect(viewModel.healthMessage == expected)
            #expect(!viewModel.backendReady)
            // Failure responses still refresh the supported model list.
            #expect(viewModel.availableModels == ["deepseek-flash"])
        }
    }

    @Test
    func modelUnavailableWithoutListStaysFailed() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.availableModels = ["kept"]
        actions.health = BackendHealth(
            status: .modelUnavailable,
            message: "Required DeepSeek model is unavailable",
            availableModels: []
        )
        await viewModel.testConnection()
        #expect(viewModel.connectionTest == .failed("所需模型不可用，请更换模型或检查服务"))
        #expect(!viewModel.backendReady)
        #expect(viewModel.availableModels == ["kept"])
    }

    @Test
    func modelUnavailableWithListAdoptsPreferredDeepSeekModel() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.deepSeekModel = "missing-model"
        actions.health = BackendHealth(
            status: .modelUnavailable,
            message: "Selected DeepSeek model is unavailable",
            availableModels: ["deepseek-flash", "deepseek-v4-pro"]
        )
        await viewModel.testConnection()
        #expect(viewModel.connectionTest == .healthy("DeepSeek 后端已就绪"))
        #expect(viewModel.backendReady)
        #expect(viewModel.deepSeekModel == "deepseek-flash")
        #expect(actions.deepSeekModels == ["deepseek-flash"])
        #expect(viewModel.availableModels == ["deepseek-flash"])
    }

    @Test
    func configuredKeyHidesEntryUntilReplaceAndClearsDraftOnSwitch() {
        let (viewModel, _) = makeViewModel(keyConfigured: true)
        #expect(!viewModel.showsKeyEntry)
        #expect(!viewModel.isReplacingKey)
        viewModel.beginReplaceKey()
        #expect(viewModel.showsKeyEntry)
        #expect(viewModel.isReplacingKey)
        viewModel.keyDraft = "sk-should-not-stick"
        viewModel.cancelReplaceKey()
        #expect(!viewModel.showsKeyEntry)
        #expect(viewModel.keyDraft == "")
        viewModel.beginReplaceKey()
        viewModel.keyDraft = "sk-draft"
        viewModel.selectBackend(.local)
        #expect(!viewModel.isReplacingKey)
        #expect(viewModel.keyDraft == "")
        #expect(viewModel.keyConfigured)
    }

    @Test
    func commitDeepSeekModelForwardsSelection() {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.deepSeekModel = "deepseek-v4-pro"
        viewModel.commitDeepSeekModel()
        #expect(viewModel.deepSeekModel == "deepseek-flash")
        #expect(actions.deepSeekModels == ["deepseek-flash"])
    }

    @Test
    func nonHealthyStatusPreservesModelsWhenResponseHasNone() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.availableModels = ["kept"]
        actions.health = BackendHealth(status: .unavailable, message: "down", availableModels: [])
        await viewModel.testConnection()
        #expect(viewModel.availableModels == ["kept"])
        #expect(!viewModel.backendReady)
    }

    @Test
    func keychainFailureShowsAnActionableNonSecretMessage() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.keyDraft = "sk-new"
        actions.saveKeyError = CredentialStoreError.keychainFailure(status: -34018)
        await viewModel.saveKey()
        guard case .failure(let message) = viewModel.keyOperation else {
            Issue.record("expected keyOperation to be .failure")
            return
        }
        #expect(message == "无法访问系统钥匙串，请检查钥匙串权限后重试。")
        #expect(!message.contains("sk-"))

        actions.saveKeyError = CredentialStoreError.invalidValue
        await viewModel.saveKey()
        guard case .failure(let invalidMessage) = viewModel.keyOperation else {
            Issue.record("expected keyOperation to be .failure")
            return
        }
        #expect(invalidMessage == "API Key 格式无效")
    }

    @Test
    func arbitraryErrorsNeverRenderSecretLikeText() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        let secretError = NSError(
            domain: "Upstream",
            code: 500,
            userInfo: [NSLocalizedDescriptionKey: "upstream 500: Authorization Bearer sk-secret-abcdef123"]
        )
        viewModel.keyDraft = "sk-new"
        actions.saveKeyError = secretError
        await viewModel.saveKey()
        guard case .failure(let keyMessage) = viewModel.keyOperation else {
            Issue.record("expected keyOperation to be .failure")
            return
        }
        #expect(keyMessage == UIFeedback.genericErrorMessage)
        #expect(!keyMessage.contains("sk-secret"))

        actions.testConnectionError = secretError
        await viewModel.testConnection()
        guard case .failed(let testMessage) = viewModel.connectionTest else {
            Issue.record("expected connectionTest to be .failed")
            return
        }
        #expect(testMessage == UIFeedback.genericErrorMessage)
        #expect(!testMessage.contains("sk-secret"))
    }

    @Test
    func localConfigurationCommitForwardsLoopbackURLAndModel() {
        let (viewModel, actions) = makeViewModel(backend: .local)
        viewModel.localBaseURL = "http://127.0.0.1:11434/v1"
        viewModel.availableModels = ["qwen3:8b"]
        viewModel.localModel = "qwen3:8b"
        viewModel.commitLocalConfiguration()
        #expect(actions.localConfigurations.count == 1)
        #expect(actions.localConfigurations.first?.baseURL == "http://127.0.0.1:11434/v1")
        #expect(actions.localConfigurations.first?.model == "qwen3:8b")
    }

    @Test
    func permissionAndSystemSettingsActionsForwardKind() {
        let (viewModel, actions) = makeViewModel()
        viewModel.requestPermission(.accessibility)
        viewModel.requestPermission(.screenCapture)
        viewModel.openSystemSettings(.screenCapture)
        viewModel.refreshPermissions()
        #expect(actions.permissionRequests == [.accessibility, .screenCapture])
        #expect(actions.openedSystemSettings == [.screenCapture])
        #expect(actions.permissionRefreshCount == 1)
    }

    @Test
    func exclusionActionsForward() {
        let (viewModel, actions) = makeViewModel()
        viewModel.addCurrentAppTranslation()
        viewModel.chooseTranslatedApplications()
        viewModel.removeTranslationApplication(bundleIdentifier: "com.example.app")
        #expect(actions.addExclusionCallCount == 1)
        #expect(actions.chooseApplicationsCallCount == 1)
        #expect(actions.removedExclusions == ["com.example.app"])
    }

    @Test
    func clearCacheRequiresConfirmation() async {
        let (viewModel, actions) = makeViewModel()
        viewModel.requestClearCache()
        #expect(viewModel.isClearCacheConfirmationPresented)
        #expect(actions.clearCacheCallCount == 0)
        await viewModel.confirmClearCache()
        #expect(actions.clearCacheCallCount == 1)
        #expect(!viewModel.isClearCacheConfirmationPresented)
    }

    @Test
    func openLogsAndQuitForward() {
        let (viewModel, actions) = makeViewModel()
        viewModel.openLogs()
        viewModel.quit()
        #expect(actions.openLogsCallCount == 1)
        #expect(actions.quitCallCount == 1)
    }

    @Test
    func permissionSnapshotDefaultsToNothingGranted() {
        let viewModel = SettingsViewModel(actions: SpyActions())
        #expect(viewModel.permissionSnapshot.accessibilityTrusted == false)
        #expect(viewModel.permissionSnapshot.screenCaptureAuthorized == false)
    }

    @Test
    func githubStarPromptShowsByDefaultAndDismissesIdempotently() {
        let (viewModel, actions) = makeViewModel()
        #expect(!viewModel.isGitHubStarPromptDismissed)
        #expect(viewModel.showsGitHubStarBanner)

        viewModel.dismissGitHubStarPrompt()
        #expect(viewModel.isGitHubStarPromptDismissed)
        #expect(!viewModel.showsGitHubStarBanner)
        #expect(actions.dismissGitHubStarPromptCallCount == 1)

        viewModel.dismissGitHubStarPrompt()
        #expect(actions.dismissGitHubStarPromptCallCount == 1)
    }

    @Test
    func openGitHubRepositoryFromBannerDismissesOnceAndOpens() {
        let (viewModel, actions) = makeViewModel()
        viewModel.openGitHubRepository(dismissStarBanner: true)
        #expect(actions.openGitHubRepositoryCallCount == 1)
        #expect(actions.dismissGitHubStarPromptCallCount == 1)
        #expect(!viewModel.showsGitHubStarBanner)

        viewModel.openGitHubRepository()
        #expect(actions.openGitHubRepositoryCallCount == 2)
        #expect(actions.dismissGitHubStarPromptCallCount == 1)
    }

    @Test
    func openGitHubRepositoryFromAboutDoesNotDismissBanner() {
        let (viewModel, actions) = makeViewModel()
        viewModel.openGitHubRepository(dismissStarBanner: false)
        #expect(actions.openGitHubRepositoryCallCount == 1)
        #expect(actions.dismissGitHubStarPromptCallCount == 0)
        #expect(viewModel.showsGitHubStarBanner)
    }

    @Test
    func switchingTabOrBackendCancelsScreenshotHotkeyRecording() {
        let (viewModel, actions) = makeViewModel()
        viewModel.beginRecordingScreenshotHotkey()
        #expect(viewModel.isRecordingScreenshotHotkey)

        viewModel.selectedTab = .backend
        #expect(!viewModel.isRecordingScreenshotHotkey)
        #expect(actions.cancelHotkeyRecordingCount == 1)

        viewModel.selectedTab = .translation
        viewModel.beginRecordingScreenshotHotkey()
        #expect(viewModel.isRecordingScreenshotHotkey)

        viewModel.selectBackend(.local)
        #expect(!viewModel.isRecordingScreenshotHotkey)
        #expect(actions.cancelHotkeyRecordingCount == 2)
    }

    @Test
    func invalidLocalURLRejectsCommitAndTestConnectionWithoutSuccessFeedback() async {
        let (viewModel, actions) = makeViewModel(backend: .local)
        viewModel.localBaseURL = "https://example.com/v1"
        viewModel.localModel = "qwen3:8b"

        viewModel.commitLocalConfiguration()
        #expect(actions.localConfigurations.isEmpty)
        #expect(viewModel.actionFeedbackMessage == nil)
        #expect(viewModel.healthMessage == "请使用本机回环服务地址")
        #expect(viewModel.connectionTest == .failed("请使用本机回环服务地址"))

        await viewModel.testConnection()
        #expect(actions.testConnectionCallCount == 0)
        #expect(!viewModel.backendReady)
        #expect(viewModel.connectionTest == .failed("请使用本机回环服务地址"))
    }

    @Test
    func editingLocalURLThenTestingConnectionCommitsDraftBeforeHealthCheck() async {
        let (viewModel, actions) = makeViewModel(backend: .local)
        viewModel.syncAppliedLocalConfiguration(baseURL: "http://127.0.0.1:11434/v1", model: "qwen3:8b")
        viewModel.localBaseURL = "http://127.0.0.1:11435/v1"
        viewModel.localModel = "qwen3:8b"
        actions.health = BackendHealth(status: .healthy, message: "本地已就绪", availableModels: ["qwen3:8b"])

        await viewModel.testConnection()

        #expect(actions.localConfigurations.count == 1)
        #expect(actions.localConfigurations.first?.baseURL == "http://127.0.0.1:11435/v1")
        #expect(actions.testConnectionCallCount == 1)
        #expect(viewModel.backendReady)
    }

    @Test
    func staleAsyncBackendOperationsAreDiscardedAfterBackendSwitch() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true, backend: .deepSeekCloud)
        actions.health = BackendHealth(status: .healthy, message: "cloud ok", availableModels: ["deepseek-flash"])
        actions.onBeforeTestConnection = {
            viewModel.selectBackend(.local)
        }

        await viewModel.testConnection()

        #expect(viewModel.selectedBackend == .local)
        #expect(!viewModel.backendReady)
        #expect(viewModel.availableModels.isEmpty)
        #expect(viewModel.connectionTest == .idle)

        actions.onBeforeTestConnection = nil
        viewModel.selectBackend(.deepSeekCloud)
        viewModel.keyDraft = "sk-race"
        actions.onBeforeSaveKey = {
            viewModel.selectBackend(.local)
        }
        await viewModel.saveKey()
        #expect(viewModel.selectedBackend == .local)
        #expect(!viewModel.backendReady)
        #expect(viewModel.keyOperation == .idle)

        actions.onBeforeSaveKey = nil
        viewModel.selectBackend(.deepSeekCloud)
        viewModel.keyConfigured = true
        actions.onBeforeDeleteKey = {
            viewModel.selectBackend(.local)
            viewModel.backendReady = true
        }
        viewModel.requestDeleteKey()
        await viewModel.confirmDeleteKey()
        #expect(viewModel.selectedBackend == .local)
        #expect(viewModel.backendReady)
        #expect(viewModel.keyOperation == .idle)
    }

    @Test
    func confirmationDialogsProtectFocusAndPreventReentry() async {
        let (viewModel, actions) = makeViewModel(keyConfigured: true)
        viewModel.requestDeleteKey()
        viewModel.cancelDeleteKey()
        #expect(actions.modalDialogTransitions == [true, false])

        // Re-entrant delete while in progress is ignored.
        viewModel.keyOperation = .inProgress
        await viewModel.confirmDeleteKey()
        #expect(actions.deleteKeyCallCount == 0)
        viewModel.keyOperation = .idle

        // Clear cache sets loading flag and prevents overlapping confirmations.
        var reentrantAttempted = false
        actions.onBeforeClearCache = {
            #expect(viewModel.isClearingCache)
            reentrantAttempted = true
            await viewModel.confirmClearCache()
        }
        viewModel.requestClearCache()
        await viewModel.confirmClearCache()
        #expect(reentrantAttempted)
        #expect(!viewModel.isClearingCache)
        #expect(actions.clearCacheCallCount == 1)
        #expect(actions.modalDialogTransitions == [true, false, true, false])
    }

    @Test
    func quitForwardsAtMostOnce() {
        let (viewModel, actions) = makeViewModel()
        viewModel.quit()
        viewModel.quit()
        #expect(viewModel.isQuitting)
        #expect(actions.quitCallCount == 1)
    }
}
