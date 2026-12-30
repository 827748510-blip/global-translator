import AppKit
import Foundation
import os
import UniformTypeIdentifiers
import GlobalTranslatorCapture
import GlobalTranslatorCore
import GlobalTranslatorUI

public enum ApplicationActionError: Error, Equatable, Sendable, UISafeError {
    case invalidAPIKey
    case backendUnhealthy(BackendHealthStatus)
    case localEndpointInvalid
    case backendNotSelected

    public var uiSafeDescription: String {
        switch self {
        case .invalidAPIKey:
            return "API Key 无效，请检查后重试"
        case .backendUnhealthy(let status):
            return status == .healthy ? "操作失败，请稍后重试。" : status.uiSafeFailureMessage
        case .localEndpointInvalid:
            return "请使用本机回环服务地址"
        case .backendNotSelected:
            return "后端配置无效，请重新选择"
        }
    }
}

extension ApplicationController {
    public func setAutomaticTranslation(_ enabled: Bool) {
        if !enabled {
            disableAutomaticTranslation()
            return
        }
        automaticRequestToken &+= 1
        automaticEnableTask?.cancel()
        automaticEnableTask = nil
        automaticEnablePending = true
        let requestToken = automaticRequestToken
        viewModel.permissionSnapshot = components.permissionController.snapshot
        guard viewModel.canEnableAutomaticTranslation else {
            automaticEnablePending = false
            viewModel.isVerifyingAutomaticTranslation = false
            viewModel.isAutomaticTranslationEnabled = false
            session?.setBridgeActive(false)
            viewModel.healthMessage = viewModel.automaticEnableBlockedReason
            applyStatus(.off)
            return
        }
        viewModel.isAutomaticTranslationEnabled = false
        viewModel.isVerifyingAutomaticTranslation = true
        configuration.autoTranslateEnabled = false
        let expectedBackend = configuration.backend
        automaticEnableTask = Task { @MainActor [weak self] in
            guard let self,
                  self.started,
                  self.configuration.backend == expectedBackend,
                  self.automaticEnablePending,
                  self.automaticRequestToken == requestToken,
                  !Task.isCancelled else { return }
            let health = await self.components.backendFactory.healthCheck(
                kind: expectedBackend,
                configuration: self.configuration,
                credentials: self.components.credentialStore
            )
            guard self.started,
                  self.configuration.backend == expectedBackend,
                  self.automaticEnablePending,
                  self.automaticRequestToken == requestToken,
                  !Task.isCancelled else { return }
            guard health.status == .healthy else {
                self.automaticEnablePending = false
                self.automaticEnableTask = nil
                self.viewModel.isVerifyingAutomaticTranslation = false
                self.viewModel.isAutomaticTranslationEnabled = false
                if health.status == .unavailable {
                    // Transient failure (cold local model, sleeping backend):
                    // keep the user's saved intent and let the retry loop
                    // flip the switch on once the backend recovers — a cold
                    // start must not silently erase the preference.
                    self.configuration.autoTranslateEnabled = true
                    self.scheduleBackendRetry(healthToken: self.backendHealthToken)
                } else {
                    self.configuration.autoTranslateEnabled = false
                }
                self.session?.setBridgeActive(false)
                self.session?.stop()
                self.viewModel.healthMessage = health.status.uiSafeFailureMessage
                self.applyStatus(.error)
                self.queueSave()
                return
            }
            self.applyHealth(health)
            guard self.viewModel.canEnableAutomaticTranslation else {
                self.automaticEnablePending = false
                self.automaticEnableTask = nil
                self.viewModel.isVerifyingAutomaticTranslation = false
                self.viewModel.isAutomaticTranslationEnabled = false
                self.configuration.autoTranslateEnabled = false
                self.session?.setBridgeActive(false)
                self.session?.stop()
                self.applyStatus(.off)
                return
            }
            self.viewModel.isVerifyingAutomaticTranslation = false
            self.viewModel.isAutomaticTranslationEnabled = true
            self.automaticEnablePending = false
            self.automaticEnableTask = nil
            self.configuration.autoTranslateEnabled = true
            self.session?.setBridgeActive(true)
            self.startWindowSessionIfPermitted()
            self.queueSave()
        }
    }

    public func setSelectionTranslate(_ enabled: Bool) {
        configuration.selectionTranslateEnabled = enabled
        viewModel.isSelectionTranslateEnabled = enabled
        selectionTranslate?.setEnabled(enabled)
        queueSave()
    }

    public func setVideoTranslate(_ enabled: Bool) {
        configuration.videoTranslateEnabled = enabled
        viewModel.isVideoTranslateEnabled = enabled
        videoASR?.setVideoTranslateEnabled(enabled)
        queueSave()
    }

    public func setPromptOptimizeMode(_ mode: PromptOptimizeMode) {
        viewModel.promptOptimizeMode = mode
        guard configuration.promptOptimizeMode != mode else {
            selectionTranslate?.setOptimizeMode(mode)
            screenshotTranslate?.setOptimizeMode(mode)
            return
        }
        configuration.promptOptimizeMode = mode
        bridgeCacheRevision &+= 1
        selectionTranslate?.setOptimizeMode(mode)
        screenshotTranslate?.setOptimizeMode(mode)
        queueSave()
    }

    public func setAutoCopyScreenshotTranslation(_ enabled: Bool) {
        configuration.autoCopyScreenshotTranslation = enabled
        viewModel.autoCopyScreenshotTranslation = enabled
        screenshotTranslate?.setAutoCopy(enabled)
        queueSave()
    }

    public func setSaveScreenshotImage(_ enabled: Bool) {
        configuration.saveScreenshotImage = enabled
        viewModel.saveScreenshotImage = enabled
        screenshotTranslate?.setSaveImage(enabled)
        queueSave()
    }

    public func setCopyScreenshotImage(_ enabled: Bool) {
        configuration.copyScreenshotImage = enabled
        viewModel.copyScreenshotImage = enabled
        screenshotTranslate?.setCopyImage(enabled)
        queueSave()
    }

    public func chooseScreenshotSaveDirectory() {
        guard started else { return }
        if let existing = screenshotDirectoryPicker, existing.isVisible { return }
        // A previous picker may have been dismissed without its completion
        // running (for example when the dropdown panel lost key status).
        screenshotDirectoryPicker = nil
        let panel = NSOpenPanel()
        panel.title = "选择截图保存位置"
        panel.message = "截图保存和自动存图都会放到这个文件夹；不存在时会自动创建。"
        panel.prompt = "选择文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        let current = URL(fileURLWithPath: configuration.screenshotSaveDirectory, isDirectory: true)
        panel.directoryURL = ScreenshotImageIO.existingDirectoryOrAncestor(for: current)
        screenshotDirectoryPicker = panel
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self, panel] response in
            guard let self else { return }
            self.statusItem?.endModalPicker(restoreFocus: true)
            if self.screenshotDirectoryPicker === panel {
                self.screenshotDirectoryPicker = nil
            }
            guard self.started, response == .OK, let url = panel.urls.first else { return }
            self.setScreenshotSaveDirectory(url.path)
        }
        // The settings surface is a nonactivating panel. Attaching a sheet to
        // it can fail and leave the picker state stuck; present a standalone
        // open panel instead.
        statusItem?.beginModalPicker()
        NSApplication.shared.activate()
        panel.begin(completionHandler: completion)
    }

    public func openScreenshotSaveDirectory() {
        guard started else { return }
        let target = URL(fileURLWithPath: configuration.screenshotSaveDirectory, isDirectory: true)
        do {
            try ScreenshotImageIO.ensureDirectory(at: target)
            NSWorkspace.shared.open(target)
        } catch {
            let fallback = ScreenshotImageIO.existingDirectoryOrAncestor(for: target)
            NSWorkspace.shared.open(fallback)
        }
    }

    public func resetScreenshotSaveDirectory() {
        guard started else { return }
        setScreenshotSaveDirectory(AppConfiguration.defaultScreenshotSaveDirectory)
    }

    public func setScreenshotSaveDirectory(_ path: String) {
        let resolved = AppConfiguration.normalizedScreenshotSaveDirectory(path)
        configuration.screenshotSaveDirectory = resolved
        viewModel.screenshotSaveDirectory = resolved
        screenshotTranslate?.setSaveDirectory(resolved)
        queueSave()
    }

    public func setScreenshotTranslateHotkey(_ spec: KeyboardShortcutSpec) {
        let resolved = spec.isValid ? spec : .screenshotTranslateDefault
        configuration.screenshotTranslateHotkey = resolved
        viewModel.screenshotTranslateHotkey = resolved
        screenshotTranslate?.updateHotkey(resolved)
        viewModel.screenshotHotkeyConflictMessage = screenshotTranslate?.lastHotkeyError ?? spec.conflictWarning
        queueSave()
    }

    public func beginScreenshotHotkeyRecording() {
        cancelScreenshotHotkeyRecording()
        viewModel.isRecordingScreenshotHotkey = true
        viewModel.screenshotHotkeyConflictMessage = nil
        screenshotTranslate?.setHotkeySuspended(true)
        hotkeyRecordingMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleScreenshotHotkeyRecording(event) ? nil : event
        }
    }

    public func cancelScreenshotHotkeyRecording() {
        let wasRecording = hotkeyRecordingMonitor != nil || viewModel.isRecordingScreenshotHotkey
        if let hotkeyRecordingMonitor {
            NSEvent.removeMonitor(hotkeyRecordingMonitor)
            self.hotkeyRecordingMonitor = nil
        }
        viewModel.isRecordingScreenshotHotkey = false
        if wasRecording {
            screenshotTranslate?.setHotkeySuspended(false)
        }
    }

    @discardableResult
    func handleScreenshotHotkeyRecording(_ event: NSEvent) -> Bool {
        guard viewModel.isRecordingScreenshotHotkey,
              viewModel.selectedTab == .translation,
              statusItem?.isDropdownVisible == true else {
            cancelScreenshotHotkeyRecording()
            return false
        }
        if event.keyCode == KeyboardShortcutSpec.KeyCode.escape {
            cancelScreenshotHotkeyRecording()
            return true
        }
        let spec = KeyboardShortcutSpec(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
        guard spec.isValid else {
            viewModel.screenshotHotkeyConflictMessage = KeyboardShortcutSupport.invalidCopy
            return true
        }
        cancelScreenshotHotkeyRecording()
        setScreenshotTranslateHotkey(spec)
        return true
    }

    public func selectBackend(_ kind: BackendKind) {
        guard configuration.backend != kind else { return }
        cancelScreenshotHotkeyRecording()
        backendHealthToken &+= 1
        backendRequestGeneration &+= 1
        bridgeCacheRevision &+= 1
        let previousSession = session
        disableAutomaticTranslation()
        configuration.backend = kind
        viewModel.selectedBackend = kind
        viewModel.isReplacingKey = false
        viewModel.keyDraft = ""
        viewModel.backendReady = false
        viewModel.connectionTest = .idle
        viewModel.availableModels = []
        viewModel.keyConfigured = configuration.deepSeekAPIKeyConfigured
        selectionTranslate?.setBackend(kind)
        screenshotTranslate?.setBackend(kind)
        weChatChatAnalyzer?.setBackend(kind)
        Task { await previousSession?.clearCache() }
        rebuildSession()
        queueSave()
        // Wire overlay / bridge / 滑词 immediately so translate can run
        // without waiting on a health check. DeepSeek must not `read()`
        // Keychain here; `makeBackend` only holds the store.
        if let backend = try? components.backendFactory.makeBackend(
            kind: kind,
            configuration: configuration,
            credentials: components.credentialStore
        ) {
            applySessionBackends(overlay: backend, configuration: configuration)
        }
        // Homebrew Ollama is stopped when moving to cloud and started before
        // the local health check when moving back. The reconciler is async so
        // brew never blocks the settings UI.
        scheduleOllamaLifecycleSync()
    }

    public func saveAPIKey(_ draft: String) async throws {
        let value: String
        do {
            value = try DeepSeekAPIKeyValidator.normalized(draft)
        } catch {
            throw ApplicationActionError.invalidAPIKey
        }
        guard configuration.backend == .deepSeekCloud else {
            throw ApplicationActionError.backendNotSelected
        }
        let generation = backendRequestGeneration
        let validator = InMemoryCredentialStore(value: value)
        let health = await components.backendFactory.healthCheck(
            kind: .deepSeekCloud,
            configuration: configuration,
            credentials: validator
        )
        guard started, backendRequestGeneration == generation, configuration.backend == .deepSeekCloud else {
            throw ApplicationActionError.backendNotSelected
        }
        guard health.status == .healthy
            || (health.status == .modelUnavailable && !health.availableModels.isEmpty) else {
            throw ApplicationActionError.backendUnhealthy(health.status)
        }
        let credentialStore = components.credentialStore
        try await Task.detached(priority: .userInitiated) {
            try credentialStore.save(apiKey: value)
        }.value
        persistDeepSeekAPIKeyConfigured(true)
        guard started, backendRequestGeneration == generation, configuration.backend == .deepSeekCloud else {
            return
        }
        viewModel.isReplacingKey = false
        viewModel.keyDraft = ""
        let supportedModels = health.availableModels.filter(AppConfiguration.isSupportedDeepSeekModel)
        viewModel.availableModels = supportedModels
        if !supportedModels.isEmpty {
            let picked = AppConfiguration.preferredDeepSeekModel(
                current: configuration.deepSeekModel,
                available: supportedModels
            )
            configuration.deepSeekModel = picked
            viewModel.deepSeekModel = picked
        }
        viewModel.backendReady = health.status == .healthy
            || supportedModels.contains(
                AppConfiguration.resolvedDeepSeekModel(configuration.deepSeekModel)
            )
        if health.status == .healthy {
            viewModel.healthMessage = health.message
        } else if viewModel.backendReady {
            viewModel.healthMessage = "DeepSeek 后端已就绪"
        } else {
            viewModel.healthMessage = health.status.uiSafeFailureMessage
        }
        if let backend = try? components.backendFactory.makeBackend(
            kind: configuration.backend,
            configuration: configuration,
            credentials: components.credentialStore
        ) {
            applySessionBackends(overlay: backend, configuration: configuration)
        }
        queueSave()
    }

    public func deleteAPIKey() async throws {
        let generation = backendRequestGeneration
        let expectedBackend = configuration.backend
        let credentialStore = components.credentialStore
        try await Task.detached(priority: .userInitiated) {
            try credentialStore.delete()
        }.value
        persistDeepSeekAPIKeyConfigured(false)
        guard started, backendRequestGeneration == generation, configuration.backend == expectedBackend else {
            return
        }
        viewModel.isReplacingKey = false
        viewModel.keyDraft = ""
        viewModel.backendReady = false
        viewModel.availableModels = []
        viewModel.isVerifyingAutomaticTranslation = false
        viewModel.isAutomaticTranslationEnabled = false
        configuration.autoTranslateEnabled = false
        session?.setBridgeActive(false)
        session?.stop()
        await session?.clearCache()
        queueSave()
        applyStatus(.off)
    }

    public func testConnection() async throws -> BackendHealth {
        backendRefreshTask?.cancel()
        backendRefreshTask = nil
        backendRetryTask?.cancel()
        backendRetryTask = nil
        let generation = backendRequestGeneration
        let expectedBackend = configuration.backend
        let expectedLocalURL = configuration.localBaseURL
        let expectedLocalModel = configuration.localModel
        let health = await components.backendFactory.healthCheck(
            kind: expectedBackend,
            configuration: configuration,
            credentials: components.credentialStore
        )
        guard started,
              backendRequestGeneration == generation,
              configuration.backend == expectedBackend,
              (expectedBackend != .local
                || (configuration.localBaseURL == expectedLocalURL && configuration.localModel == expectedLocalModel)) else {
            return health
        }
        applyHealth(health)
        rewireDeepSeekSessionIfAdoptedModelDiffers(from: health)
        return health
    }

    /// After a successful DeepSeek health, `applyHealth` may adopt a different
    /// model id. Rewire backends to that id without leaving overlay stopped.
    func rewireDeepSeekSessionIfAdoptedModelDiffers(from health: BackendHealth) {
        guard configuration.backend == .deepSeekCloud else { return }
        let healthOK = health.status == .healthy
            || (health.status == .modelUnavailable && !health.availableModels.isEmpty)
        guard healthOK else { return }
        let adopted = AppConfiguration.resolvedDeepSeekModel(configuration.deepSeekModel)
        guard session?.configuredModel != adopted else { return }
        rewireDeepSeekBackendsPreservingCapture()
    }

    public func setLocalConfiguration(baseURL: String, model: String) {
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL) else {
            viewModel.healthMessage = ApplicationActionError.localEndpointInvalid.uiSafeDescription
            return
        }
        let validatedURL: URL
        do {
            validatedURL = try EndpointValidator.validateLocalBaseURL(url)
        } catch {
            viewModel.healthMessage = ApplicationActionError.localEndpointInvalid.uiSafeDescription
            return
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousURL = configuration.localBaseURL
        let previousModel = configuration.localModel
        let urlChanged = validatedURL != previousURL
        let modelChanged = trimmedModel != previousModel
        let modelInValidatedCatalog = !urlChanged
            && configuration.backend == .local
            && viewModel.backendReady
            && !trimmedModel.isEmpty
            && viewModel.availableModels.contains(trimmedModel)

        configuration.localBaseURL = validatedURL
        configuration.localModel = trimmedModel
        viewModel.localBaseURL = validatedURL.absoluteString
        viewModel.localModel = trimmedModel
        viewModel.syncAppliedLocalConfiguration(
            baseURL: validatedURL.absoluteString,
            model: trimmedModel
        )

        if urlChanged || modelChanged {
            bridgeCacheRevision &+= 1
        }

        if modelInValidatedCatalog {
            guard modelChanged else { return }
            let wasRunning = session?.isRunning == true
            let wasBridgeActive = session?.isBridgeActive == true
            if let backend = try? components.backendFactory.makeBackend(
                kind: .local,
                configuration: configuration,
                credentials: components.credentialStore
            ) {
                applySessionBackends(overlay: backend, configuration: configuration)
                if wasBridgeActive {
                    session?.setBridgeActive(true)
                }
                if wasRunning || (wasBridgeActive && viewModel.isAutomaticTranslationEnabled) {
                    startWindowSessionIfPermitted()
                }
            }
            queueSave()
            return
        }

        backendHealthToken &+= 1
        backendRequestGeneration &+= 1
        viewModel.backendReady = false
        let previousSession = session
        disableAutomaticTranslation()
        Task { await previousSession?.clearCache() }
        rebuildSession()
        queueSave()
        scheduleBackendRefresh()
    }

    public func setDeepSeekModel(_ model: String) {
        let trimmed = AppConfiguration.resolvedDeepSeekModel(model)
        guard trimmed.utf8.count <= 256 else { return }
        let modelChanged = configuration.deepSeekModel != trimmed
        configuration.deepSeekModel = trimmed
        viewModel.deepSeekModel = trimmed
        if !viewModel.availableModels.isEmpty, !viewModel.availableModels.contains(trimmed) {
            viewModel.backendReady = false
        }
        guard modelChanged else { return }
        backendHealthToken &+= 1
        bridgeCacheRevision &+= 1
        let previousSession = session
        Task { await previousSession?.clearCache() }
        rebuildSession()
        queueSave()
        if configuration.backend == .deepSeekCloud {
            applyDeepSeekSessionBackendsWithoutHealthCheck()
        } else {
            scheduleBackendRefresh()
        }
    }

    public func refreshPermissions() {
        guard started else { return }
        let previous = viewModel.permissionSnapshot
        let snapshot = components.permissionController.snapshot
        viewModel.permissionSnapshot = snapshot
        let isProtected = snapshot.sessionLocked
            || snapshot.secureInputEnabled
            || components.permissionController.isFocusedElementSecureTextField
        if isProtected {
            overlay?.hideAll()
            screenshotTranslate?.handleProtectionState()
            selectionTranslate?.handleProtectionState()
            videoASR?.handleProtectionState()
        }
        let grantsChanged = previous.accessibilityTrusted != snapshot.accessibilityTrusted
            || previous.screenCaptureAuthorized != snapshot.screenCaptureAuthorized
        guard !configurationLoadFailed else { return }
        guard snapshot.hasCaptureAccess else {
            // Overlay capture cannot run. The extension bridge may keep
            // serving page text only while the master switch is on *and*
            // the backend is still ready — do not revive the switch after a
            // failed health check or while enable is in flight.
            if configuration.autoTranslateEnabled || viewModel.isAutomaticTranslationEnabled || automaticEnablePending {
                session?.stop()
            }
            if configuration.autoTranslateEnabled, viewModel.canEnableAutomaticTranslation {
                session?.setBridgeActive(true)
                viewModel.isAutomaticTranslationEnabled = true
                applyStatus(.missingPermission)
            } else if !automaticEnablePending {
                viewModel.isAutomaticTranslationEnabled = false
                session?.setBridgeActive(false)
                if !configuration.autoTranslateEnabled {
                    applyStatus(.off)
                }
            }
            return
        }
        if grantsChanged, viewModel.backendReady {
            viewModel.healthMessage = "权限状态已更新"
            if viewModel.isAutomaticTranslationEnabled {
                session?.stop()
                session?.start()
            }
        }
        if configuration.autoTranslateEnabled,
           !viewModel.isAutomaticTranslationEnabled,
           !automaticEnablePending,
           viewModel.canEnableAutomaticTranslation {
            maybeStartPersistedSession()
        }
    }

    public func requestPermission(_ kind: PermissionKind) {
        switch kind {
        case .accessibility:
            _ = components.permissionController.requestAccessibilityPermission()
        case .screenCapture:
            _ = components.permissionController.requestScreenCapturePermission()
        }
        refreshPermissions()
        schedulePermissionRefresh(kind)
    }

    private func schedulePermissionRefresh(_ kind: PermissionKind) {
        permissionRefreshToken &+= 1
        permissionRefreshTask?.cancel()
        let refreshToken = permissionRefreshToken
        permissionRefreshTask = Task { @MainActor [weak self] in
            let delays: [UInt64] = [250_000_000, 1_000_000_000, 3_000_000_000, 6_000_000_000]
            for delay in delays {
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
                guard let self,
                      self.started,
                      self.permissionRefreshToken == refreshToken,
                      !Task.isCancelled else { return }
                self.refreshPermissions()
                let snapshot = self.viewModel.permissionSnapshot
                let granted = kind == .accessibility
                    ? snapshot.accessibilityTrusted
                    : snapshot.screenCaptureAuthorized
                if granted { break }
            }
            guard let self, self.permissionRefreshToken == refreshToken else { return }
            self.permissionRefreshTask = nil
        }
    }

    public func openSystemSettings(_ kind: PermissionKind) {
        let index: Int
        switch kind {
        case .accessibility: index = 0
        case .screenCapture: index = 1
        }
        let urls = components.permissionController.privacyURLs
        guard urls.indices.contains(index) else { return }
        NSWorkspace.shared.open(urls[index])
        schedulePermissionRefresh(kind)
    }

    public func addCurrentAppTranslation() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let candidate: TranslatedApplication?
        if let frontmost,
           let bundleID = frontmost.bundleIdentifier,
           frontmost.processIdentifier != getpid(),
           bundleID != Bundle.main.bundleIdentifier,
           bundleID != "com.maodashu.global-translator",
           Self.isSafeBundleIdentifier(bundleID) {
            recordExternalActiveApplication(frontmost)
            let name = frontmost.localizedName ?? resolvedDisplayName(for: bundleID)
            candidate = TranslatedApplication(bundleIdentifier: bundleID, displayName: name)
        } else if let fallbackBundleID = lastExternalActiveBundleID,
                  Self.isSafeBundleIdentifier(fallbackBundleID),
                  fallbackBundleID != Bundle.main.bundleIdentifier,
                  fallbackBundleID != "com.maodashu.global-translator" {
            let name = lastExternalActiveAppName ?? resolvedDisplayName(for: fallbackBundleID)
            candidate = TranslatedApplication(bundleIdentifier: fallbackBundleID, displayName: name)
        } else {
            candidate = nil
        }
        addCurrentAppCandidate(candidate)
    }

    func addCurrentAppCandidate(_ candidate: TranslatedApplication?) {
        guard started else { return }
        guard let candidate else {
            viewModel.showActionFeedback("未检测到可添加的前台应用，请先切换到目标应用或点击“选择应用…”")
            return
        }
        if configuration.translatedBundleIDs.contains(candidate.bundleIdentifier) {
            viewModel.showActionFeedback("「\(candidate.displayName)」已在翻译列表中")
            return
        }
        let beforeCount = configuration.translatedBundleIDs.count
        addApplications([candidate])
        if configuration.translatedBundleIDs.count > beforeCount {
            viewModel.showActionFeedback("已添加「\(candidate.displayName)」")
        } else {
            viewModel.showActionFeedback("无法添加当前应用，请使用“选择应用…”手动选择")
        }
    }

    public func chooseTranslatedApplications() {
        guard started else { return }
        if let existing = applicationPicker, existing.isVisible { return }
        // Recover from a picker whose completion never ran after the settings
        // dropdown resigned key.
        applicationPicker = nil
        let panel = NSOpenPanel()
        panel.title = "选择要翻译的应用"
        panel.message = "只有所选应用会被采集并翻译；未选择时不翻译任何应用。可按住 Command 多选。"
        panel.prompt = "翻译所选应用"
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        applicationPicker = panel
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self, panel] response in
            guard let self else { return }
            self.statusItem?.endModalPicker(restoreFocus: true)
            if self.applicationPicker === panel {
                self.applicationPicker = nil
            }
            guard self.started, response == .OK else { return }
            let applications = panel.urls.compactMap { url -> TranslatedApplication? in
                guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url),
                      let id = bundle.bundleIdentifier else { return nil }
                return TranslatedApplication(bundleIdentifier: id,
                    displayName: FileManager.default.displayName(atPath: url.path))
            }
            self.addApplications(applications)
        }
        // See chooseScreenshotSaveDirectory: a standalone panel works with the
        // nonactivating settings surface, and a sheet attachment can silently
        // leave the button unresponsive on later clicks.
        statusItem?.beginModalPicker()
        NSApplication.shared.activate()
        panel.begin(completionHandler: completion)
    }

    func addApplications(_ applications: [TranslatedApplication]) {
        guard started else { return }
        var identifiers = Set(configuration.translatedBundleIDs)
        let additions = applications.filter {
            Self.isSafeBundleIdentifier($0.bundleIdentifier)
                && $0.bundleIdentifier != Bundle.main.bundleIdentifier
                && $0.bundleIdentifier != "com.maodashu.global-translator"
                && identifiers.insert($0.bundleIdentifier).inserted
        }
        guard !additions.isEmpty else { return }
        configuration.translatedBundleIDs.append(contentsOf: additions.map(\.bundleIdentifier))
        viewModel.translatedApplications.append(contentsOf: additions)
        applyTranslationApplicationChanges()
    }

    public func removeTranslationApplication(bundleIdentifier: String) {
        guard started, configuration.translatedBundleIDs.contains(bundleIdentifier) else { return }
        configuration.translatedBundleIDs.removeAll { $0 == bundleIdentifier }
        viewModel.translatedApplications.removeAll { $0.bundleIdentifier == bundleIdentifier }
        applyTranslationApplicationChanges()
    }

    private func applyTranslationApplicationChanges() {
        let shouldResume = configuration.autoTranslateEnabled || automaticEnablePending
        automaticRequestToken &+= 1
        automaticEnableTask?.cancel()
        automaticEnableTask = nil
        automaticEnablePending = false
        backendHealthToken &+= 1
        backendRefreshTask?.cancel()
        backendRefreshTask = nil
        rebuildSession()
        configuration.autoTranslateEnabled = shouldResume
        viewModel.isVerifyingAutomaticTranslation = false
        viewModel.isAutomaticTranslationEnabled = false
        if viewModel.backendReady, let backend = try? components.backendFactory.makeBackend(
            kind: configuration.backend, configuration: configuration, credentials: components.credentialStore
        ) {
            applySessionBackends(overlay: backend, configuration: configuration)
            if shouldResume { maybeStartPersistedSession() }
        } else {
            scheduleBackendRefresh(startPersistedSession: shouldResume)
        }
        queueSave()
    }

    public func clearCache() async throws {
        bridgeCacheRevision &+= 1
        await session?.clearCache()
    }

    public func setModalDialogPresented(_ presented: Bool) {
        if presented {
            statusItem?.beginModalPicker()
        } else {
            statusItem?.endModalPicker(restoreFocus: true)
        }
    }

    public func openLogs() {
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.logURL.path) {
            revealLogFilesInFinder([paths.logURL])
            return
        }
        if fm.fileExists(atPath: paths.logsDirectory.path) {
            if !openLogDirectoryInFinder(paths.logsDirectory) {
                viewModel.showActionFeedback("无法打开日志目录，请检查文件权限")
            }
            return
        }
        do {
            try fm.createDirectory(at: paths.logsDirectory, withIntermediateDirectories: true)
            if !openLogDirectoryInFinder(paths.logsDirectory) {
                viewModel.showActionFeedback("无法打开日志目录，请检查文件权限")
            }
        } catch {
            viewModel.showActionFeedback("日志文件尚未生成，且无法打开日志目录")
        }
    }

    public func openGitHubRepository() {
        NSWorkspace.shared.open(AppMetadata.githubRepositoryURL)
    }

    public func dismissGitHubStarPrompt() {
        guard started else { return }
        viewModel.isGitHubStarPromptDismissed = true
        guard !configuration.githubStarPromptDismissed else { return }
        configuration.githubStarPromptDismissed = true
        queueSave()
    }

    public func quit() {
        guard !isQuitting else { return }
        isQuitting = true
        viewModel.isQuitting = true
        components.logger.event("application_quit_requested", fields: [:])
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.stop()
            self.onQuit()
        }
    }

    private func disableAutomaticTranslation() {
        automaticRequestToken &+= 1
        automaticEnableTask?.cancel()
        automaticEnableTask = nil
        automaticEnablePending = false
        viewModel.isVerifyingAutomaticTranslation = false
        viewModel.isAutomaticTranslationEnabled = false
        configuration.autoTranslateEnabled = false
        session?.setBridgeActive(false)
        session?.stop()
        applyStatus(.off)
        queueSave()
    }
}

private final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let value: OSAllocatedUnfairLock<String?>

    init(value: String?) {
        self.value = OSAllocatedUnfairLock(initialState: value)
    }

    func save(apiKey: String) throws { value.withLock { $0 = apiKey } }
    func read() throws -> String? { value.withLock { $0 } }
    func delete() throws { value.withLock { $0 = nil } }
}
