import AppKit
import Foundation
import Testing
@testable import GlobalTranslatorApp
import GlobalTranslatorCore
import GlobalTranslatorCapture
import GlobalTranslatorEngine
import GlobalTranslatorRuntime
import GlobalTranslatorUI

@MainActor
struct ConfigurationPersistenceTests {
    @Test
    func queuedConfigurationSavesLatestRevisionOnly() async throws {
        let store = RecordingConfigurationStore()
        let persistence = ConfigurationPersistence(store: store)
        var first = AppConfiguration()
        first.localModel = "first"
        var latest = first
        latest.localModel = "latest"

        persistence.enqueue(first)
        persistence.enqueue(latest)
        try await persistence.flush()

        let saves = await store.saved
        #expect(saves.last?.localModel == "latest")
        #expect(saves.count >= 1)
    }
}

@MainActor
@Suite(.serialized)
struct ApplicationControllerTests {
    @Test(arguments: ["", "removed-model"])
    func localModelCatalogRecoversConfiguration(initialModel: String) async throws {
        let transport = LocalModelCatalogTransport()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            backend: .local, localModel: initialModel
        ))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store, backendFactory: LiveTranslationBackendFactory(transport: transport)
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        // Startup uses applyHealth without the settings connection-test path.
        #expect(controller.viewModel.availableModels == ["qwen3:8b", "llama3.2:latest"])
        #expect(!controller.viewModel.backendReady)

        await controller.viewModel.testConnection()
        #expect(controller.viewModel.availableModels == ["qwen3:8b", "llama3.2:latest"])
        #expect(!controller.viewModel.backendReady)
        #expect(controller.configuration.localModel == initialModel)

        controller.viewModel.localModel = "qwen3:8b"
        controller.viewModel.commitLocalConfiguration()
        await waitForStartupHealthCheck(controller)
        await controller.viewModel.testConnection()
        #expect(controller.configuration.localModel == "qwen3:8b")
        #expect(controller.viewModel.backendReady)
        #expect(controller.viewModel.connectionTest == .healthy("本地后端已就绪"))
        #expect(controller.viewModel.availableModels == ["qwen3:8b", "llama3.2:latest"])
        await controller.stop()
        #expect(await store.saved.last?.localModel == "qwen3:8b")
        #expect(await transport.paths.contains("/v1/chat/completions"))
    }

    @Test
    func modelCatalogFollowsBackendSwitches() async throws {
        let models = ["qwen3:8b", "deepseek-flash", "deepseek-v4-pro", "llama3.2:latest"]
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    backend: .local, localModel: "qwen3:8b"
                )),
                backendFactory: StubBackendFactory(health: BackendHealth(
                    status: .healthy, message: "ok", availableModels: models
                ))
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(controller.viewModel.availableModels == models)

        controller.viewModel.selectBackend(.deepSeekCloud)
        #expect(controller.viewModel.availableModels.isEmpty)
        await controller.viewModel.testConnection()
        #expect(controller.viewModel.availableModels == ["deepseek-flash"])
        #expect(controller.configuration.localModel == "qwen3:8b")

        controller.viewModel.selectBackend(.local)
        #expect(controller.viewModel.availableModels.isEmpty)
        await controller.viewModel.testConnection()
        #expect(controller.viewModel.availableModels == models)
        #expect(controller.viewModel.localModel == "qwen3:8b")
        #expect(controller.viewModel.backendReady)
        await controller.stop()
    }

    @Test
    func redundantRootNotificationKeepsValidatedOverlayVisible() async throws {
        let monitor = FakeWindowMonitor()
        let overlay = FakeOverlay()
        let schedulerBox = SchedulerBox()
        let controller = ApplicationController(paths: try RuntimePaths(validatingRoot: temporaryRoot()), components: makeComponents(monitor: monitor, overlay: overlay, capture: SingleRegionCapturePipeline(), schedulerBox: schedulerBox))
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        monitor.emit(ActiveWindowDescriptor(pid: 42, bundleIdentifier: "qa", frame: frame, revision: 1))
        try await waitForCapture { schedulerBox.value?.submitCount == 1 }
        let region = TextRegion(id: UUID(), sourceText: "hello", screenFrame: CGRect(x: 20, y: 20, width: 80, height: 20), confidence: 1, source: .accessibility, windowRevision: 1)
        schedulerBox.emit(EngineOutput(windowRevision: 1, translations: [RenderedTranslation(region: region, text: "你好")], metrics: EngineMetrics(inputRegionCount: 1, eligibleRegionCount: 1, cacheHitCount: 0, batchCount: 1, translatedRegionCount: 1, durationMilliseconds: 1, status: .success)))
        let hides = overlay.hideCount
        monitor.emit(ActiveWindowDescriptor(pid: 42, bundleIdentifier: "qa", frame: frame, revision: 2, invalidatesOverlay: false))
        #expect(overlay.hideCount == hides)
        await controller.stop()
    }

    @Test
    func productionSchedulerDoesNotDebounceAfterCaptureAlreadyDebounced() throws {
        let components = ApplicationControllerComponents.production(paths: RuntimePaths(root: temporaryRoot()))
        let coordinator = TranslationCoordinator(backends: [])
        let scheduler = try #require(components.schedulerFactory(coordinator, { _ in }, { _ in }) as? RealtimeTranslationScheduler)
        #expect(scheduler.debounceInterval == 0)
    }

    @Test
    func completedLocalGenerationSurvivesAGapBetweenDisplayTasks() async throws {
        let transport = DelayedEchoTransport()
        let factory = LiveTranslationBackendFactory(transport: transport)
        let backend = try factory.makeBackend(kind: .local, configuration: AppConfiguration(backend: .local, localModel: "test"), credentials: RecordingCredentialStore(value: nil))
        let first = TranslationRequest(windowRevision: 1, items: [TranslationItem(id: UUID(), sourceText: "hello")])
        let firstTask = Task { try? await backend.translate(first) }
        try await waitForCapture { await transport.calls > 0 }
        firstTask.cancel()
        _ = await firstTask.value
        let second = TranslationRequest(windowRevision: 2, items: [TranslationItem(id: UUID(), sourceText: "hello")])
        let result = try await backend.translate(second)
        #expect(await transport.calls == 1)
        #expect(result.translations.first?.segmentId == second.items.first?.id)
    }

    @Test
    func identicalLocalRequestsReuseGenerationAcrossDisplayCancellation() async throws {
        let transport = DelayedEchoTransport()
        let factory = LiveTranslationBackendFactory(transport: transport)
        let backend = try factory.makeBackend(kind: .local, configuration: AppConfiguration(backend: .local, localModel: "test"), credentials: RecordingCredentialStore(value: nil))
        let first = TranslationRequest(windowRevision: 1, items: [TranslationItem(id: UUID(), sourceText: "hello")])
        let second = TranslationRequest(windowRevision: 2, items: [TranslationItem(id: UUID(), sourceText: "hello")])
        let firstTask = Task { try? await backend.translate(first) }
        try await waitForCapture { await transport.calls > 0 }
        let secondTask = Task { try await backend.translate(second) }
        firstTask.cancel()
        let result = try await secondTask.value
        _ = await firstTask.value
        #expect(await transport.calls == 1)
        #expect(result.windowRevision == 2)
        #expect(result.translations.first?.segmentId == second.items.first?.id)
    }

    @Test
    func overlayAndBridgeLocalBackendsShareOneOllamaFlight() async throws {
        let transport = OverlapEchoTransport()
        let factory = LiveTranslationBackendFactory(transport: transport)
        let configuration = AppConfiguration(backend: .local, localModel: "test")
        let credentials = RecordingCredentialStore(value: nil)
        let overlay = try factory.makeBackend(kind: .local, configuration: configuration, credentials: credentials)
        let bridge = try factory.makeBackend(kind: .local, configuration: configuration, credentials: credentials)
        let overlayRequest = TranslationRequest(
            windowRevision: 1,
            items: [TranslationItem(id: UUID(), sourceText: "overlay window text")]
        )
        let bridgeRequest = TranslationRequest(
            windowRevision: 0,
            items: [TranslationItem(id: UUID(), sourceText: "bridge page text")]
        )
        async let overlayResult = overlay.translate(overlayRequest)
        async let bridgeResult = bridge.translate(bridgeRequest)
        let results = try await (overlayResult, bridgeResult)
        #expect(results.0.translations.first?.simplifiedChineseText == "你好")
        #expect(results.1.translations.first?.simplifiedChineseText == "你好")
        #expect(await transport.calls == 2)
        #expect(await transport.maxInFlight == 1)
    }

    @Test(arguments: [CaptureError.unsupported, CaptureError.permissionRequired(.screenCapture)])
    func transientWindowCaptureFailureRequestsRefreshButPermissionsDoNot(error: CaptureError) async throws {
        let monitor = FakeWindowMonitor()
        let controller = ApplicationController(paths: try RuntimePaths(validatingRoot: temporaryRoot()), components: makeComponents(monitor: monitor, capture: CaptureErrorPipeline(error: error)))
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()
        monitor.emit(ActiveWindowDescriptor(pid: 42, bundleIdentifier: "qa", frame: CGRect(x: 0, y: 0, width: 800, height: 600), revision: 1))
        try await waitForCapture { controller.viewModel.status == .error || controller.viewModel.status == .missingPermission }
        #expect(monitor.captureRefreshRequests == (error == .unsupported ? 1 : 0))
        await controller.stop()
    }

    @Test
    func captureWaitsForLayoutToSettleBeforeReading() async throws {
        let monitor = FakeWindowMonitor()
        let capture = RecordingCaptureRevisions()
        let controller = ApplicationController(paths: try RuntimePaths(validatingRoot: temporaryRoot()), components: makeComponents(monitor: monitor, capture: capture))
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()
        monitor.emit(ActiveWindowDescriptor(pid: 42, bundleIdentifier: "qa", frame: CGRect(x: 0, y: 0, width: 800, height: 600), revision: 1))
        try await Task.sleep(for: .milliseconds(20))
        monitor.emit(ActiveWindowDescriptor(pid: 42, bundleIdentifier: "qa", frame: CGRect(x: 100, y: 0, width: 800, height: 600), revision: 2))
        try await waitForCapture { !(await capture.revisions.isEmpty) }
        #expect(await capture.revisions == [2])
        await controller.stop()
    }

    @Test(arguments: [CaptureSource.accessibility, .visionOCR])
    func visualChangeMonitoringTracksBothAXAndOCRWindows(source: CaptureSource) async throws {
        let monitor = FakeWindowMonitor()
        let controller = ApplicationController(paths: try RuntimePaths(validatingRoot: temporaryRoot()), components: makeComponents(monitor: monitor, capture: FakeCapturePipeline(source: source)))
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()
        monitor.emit(ActiveWindowDescriptor(pid: 42, bundleIdentifier: "qa", frame: CGRect(x: 0, y: 0, width: 800, height: 600), revision: 1))
        try await waitForCapture { monitor.visualUpdateCalls > 0 }
        #expect(monitor.visualUpdatesEnabled)
        await controller.stop()
    }

    @Test(arguments: [true, false])
    func protectedCaptureRecoversWithoutAXNotificationUnlessStopped(stopBeforeRecovery: Bool) async throws {
        let permission = FakePermissionController(snapshot: .allGranted)
        let monitor = FakeWindowMonitor()
        let logger = RecordingLogger()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(permission: permission, monitor: monitor, capture: CaptureErrorPipeline(error: .protected(.secureInput)), logger: logger)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()
        let initialStarts = monitor.startCount
        permission.update(PermissionSnapshot(accessibilityTrusted: true, screenCaptureAuthorized: true, secureInputEnabled: true, sessionLocked: false))
        monitor.emit(ActiveWindowDescriptor(pid: 42, bundleIdentifier: "qa", frame: CGRect(x: 0, y: 0, width: 800, height: 600), revision: 1))
        try await waitForCapture { logger.records.contains { $0.0 == "capture_protected" } }
        try await Task.sleep(for: .milliseconds(300))
        #expect(monitor.startCount == initialStarts)
        if stopBeforeRecovery { controller.session?.stop() }
        permission.update(.allGranted)
        if stopBeforeRecovery {
            try await Task.sleep(for: .milliseconds(500))
        } else {
            try await waitForCapture { monitor.startCount == initialStarts + 1 }
        }
        #expect(monitor.startCount == initialStarts + (stopBeforeRecovery ? 0 : 1))
        await controller.stop()
    }

    @Test(arguments: [true, false])
    func lateTranslationCannotRenderDuringSecureInputOrLock(secureInput: Bool) async throws {
        let permission = FakePermissionController(snapshot: .allGranted)
        let monitor = FakeWindowMonitor()
        let overlay = FakeOverlay()
        let schedulerBox = SchedulerBox()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(permission: permission, monitor: monitor, overlay: overlay, schedulerBox: schedulerBox)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()
        monitor.emit(ActiveWindowDescriptor(pid: 42, bundleIdentifier: "qa", frame: CGRect(x: 0, y: 0, width: 800, height: 600), revision: 1))
        permission.update(PermissionSnapshot(accessibilityTrusted: true, screenCaptureAuthorized: true, secureInputEnabled: secureInput, sessionLocked: !secureInput))
        let region = TextRegion(id: UUID(), sourceText: "Test", screenFrame: CGRect(x: 20, y: 20, width: 80, height: 20), confidence: 1, source: .accessibility, windowRevision: 1)
        schedulerBox.emit(EngineOutput(windowRevision: 1, translations: [RenderedTranslation(region: region, text: "测试")], metrics: EngineMetrics(inputRegionCount: 1, eligibleRegionCount: 1, cacheHitCount: 0, batchCount: 1, translatedRegionCount: 1, durationMilliseconds: 1, status: .success)))
        #expect(overlay.lastTranslations.isEmpty)
        await controller.stop()
    }

    @Test
    func localStartupDoesNotReadCloudKeychain() async throws {
        let gate = HealthCheckGate()
        let credentials = RecordingCredentialStore(value: "stored-key")
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(backend: .local, localModel: "local-test")),
                credentials: credentials,
                backendFactory: GatedBackendFactory(gate: gate)
            )
        )
        try await controller.start()
        #expect(credentials.readCount == 0)
        await gate.release(BackendHealth(status: .healthy, message: "ok"))
        await controller.stop()
    }

    @Test
    func startReturnsBeforeBackendHealthCheckFinishes() async throws {
        let gate = HealthCheckGate()
        let factory = GatedBackendFactory(gate: gate)
        let completion = CompletionProbe()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(backendFactory: factory)
        )

        let startTask = Task { @MainActor in
            try await controller.start()
            await completion.markCompleted()
        }
        await gate.waitUntilStarted()
        try await waitForCapture { await completion.completed }

        #expect(await completion.completed)

        await gate.release(BackendHealth(status: .healthy, message: "ok"))
        try await startTask.value
        await controller.stop()
    }

    @Test
    func backendHealthCompletingAfterStopCannotMutateApplicationState() async throws {
        let gate = HealthCheckGate()
        let factory = GatedBackendFactory(gate: gate)
        let monitor = FakeWindowMonitor()
        let persisted = AppConfiguration(autoTranslateEnabled: true)
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: persisted),
                credentials: RecordingCredentialStore(value: "stored-key"),
                backendFactory: factory,
                monitor: monitor
            )
        )

        let startTask = Task { @MainActor in try await controller.start() }
        await gate.waitUntilStarted()
        await controller.stop()
        await gate.release(BackendHealth(status: .healthy, message: "ok"))
        try await startTask.value
        try await Task.sleep(for: .milliseconds(20))

        #expect(!controller.started)
        #expect(!controller.viewModel.backendReady)
        #expect(controller.viewModel.status == MenuBarStatus.off)
        #expect(monitor.startCount == 0)
        #expect(controller.session == nil)
        #expect(controller.callbackBox == nil)
    }

    @Test
    func invalidConfigurationFallsBackWithoutOverwritingAndPushesSafeState() async throws {
        let store = RecordingConfigurationStore(loadError: ConfigStoreError.invalidData)
        let credentials = RecordingCredentialStore(value: nil)
        let permission = FakePermissionController(snapshot: .allGranted)
        let factory = StubBackendFactory(health: BackendHealth(status: .invalidCredentials, message: "secret"))
        let monitor = FakeWindowMonitor()
        let components = ApplicationControllerComponents(
            configurationStore: store,
            credentialStore: credentials,
            permissionController: permission,
            backendFactory: factory,
            monitorFactory: { _ in monitor },
            capturePipelineFactory: { _ in FakeCapturePipeline() },
            statusItemFactory: { _ in FakeStatusItem() },
            overlayFactory: { FakeOverlay() },
            coordinatorFactory: { _, _ in FakeCoordinator() },
            schedulerFactory: { _, _, _ in FakeScheduler() },
            logger: RecordingLogger()
        )
        let controller = ApplicationController(paths: try RuntimePaths(validatingRoot: temporaryRoot()), components: components)

        try await controller.start()
        await waitForStartupHealthCheck(controller)

        #expect(controller.configuration == AppConfiguration())
        #expect(controller.viewModel.selectedBackend == .deepSeekCloud)
        #expect(!controller.viewModel.keyConfigured)
        #expect(controller.viewModel.permissionSnapshot == .allGranted)
        #expect(controller.viewModel.healthMessage != nil)
        #expect(!controller.viewModel.healthMessage!.contains("secret"))
        #expect(await store.saved.isEmpty)
    }

    @Test
    func persistedAutomaticTranslationStartsOnlyWhenPermissionAndHealthAreReady() async throws {
        let persisted = AppConfiguration(autoTranslateEnabled: true)
        let store = RecordingConfigurationStore(configuration: persisted)
        let credentials = RecordingCredentialStore(value: "stored-key")
        let monitor = FakeWindowMonitor()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                credentials: credentials,
                monitor: monitor
            )
        )

        try await controller.start()
        await waitForStartupHealthCheck(controller)

        #expect(monitor.startCount == 1)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
    }

    @Test
    func persistedAutomaticTranslationKeepsWindowOffWhenPermissionMissing() async throws {
        let persisted = AppConfiguration(autoTranslateEnabled: true, backend: .local, localModel: "test")
        let store = RecordingConfigurationStore(configuration: persisted)
        let permission = FakePermissionController(snapshot: PermissionSnapshot(
            accessibilityTrusted: false,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        ))
        let monitor = FakeWindowMonitor()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, permission: permission, monitor: monitor)
        )

        try await controller.start()
        await waitForStartupHealthCheck(controller)

        #expect(monitor.startCount == 0)
        #expect(!controller.session!.isRunning)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        #expect(controller.configuration.autoTranslateEnabled)
        #expect(controller.viewModel.healthMessage == "需要辅助功能或屏幕录制权限")
        await controller.stop()
    }

    @Test
    func permissionRequestRefreshesAgainAfterTheSystemPromptCompletes() async throws {
        let denied = PermissionSnapshot(
            accessibilityTrusted: false,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        )
        let permission = FakePermissionController(snapshot: denied)
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(permission: permission)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        controller.requestPermission(.accessibility)
        try await Task.sleep(for: .milliseconds(150))
        permission.update(.allGranted)
        try await waitForCapture { controller.viewModel.permissionSnapshot.accessibilityTrusted }

        #expect(controller.viewModel.permissionSnapshot.accessibilityTrusted)
        #expect(permission.accessibilityRequestCount == 1)
        await controller.stop()
    }

    @Test
    func returningFromSystemSettingsRefreshesGrantsAndRestoresPersistedTranslation() async throws {
        let denied = PermissionSnapshot(accessibilityTrusted: false, screenCaptureAuthorized: false,
                                        secureInputEnabled: false, sessionLocked: false)
        let permission = FakePermissionController(snapshot: denied)
        let monitor = FakeWindowMonitor()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    autoTranslateEnabled: true, backend: .local, localModel: "local-test")),
                permission: permission, monitor: monitor
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(controller.viewModel.canEnableAutomaticTranslation)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        #expect(monitor.startCount == 0)
        // No permission request/poll is active: the user changed Settings later.
        permission.update(.allGranted)
        let delegate = DesktopApplicationDelegate(controller: controller, onQuit: {})
        delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        #expect(controller.viewModel.permissionSnapshot == .allGranted)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        #expect(monitor.startCount == 1)
        controller.refreshPermissions()
        #expect(monitor.startCount == 1)

        permission.update(denied)
        controller.refreshPermissions()
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        #expect(monitor.stopCount >= 1)
        #expect(controller.configuration.autoTranslateEnabled)
        await controller.stop()
    }

    @Test
    func permissionRefreshDoesNotEnableBridgeWhenBackendIsUnhealthy() async throws {
        let denied = PermissionSnapshot(
            accessibilityTrusted: false,
            screenCaptureAuthorized: false,
            secureInputEnabled: false,
            sessionLocked: false
        )
        let factory = StubBackendFactory(health: BackendHealth(status: .unavailable, message: "cold"))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    autoTranslateEnabled: true, backend: .local, localModel: "test")),
                permission: FakePermissionController(snapshot: denied),
                backendFactory: factory
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(!controller.viewModel.backendReady)
        #expect(!controller.viewModel.isAutomaticTranslationEnabled)
        #expect(controller.session?.isBridgeActive != true)
        let healthBefore = controller.viewModel.healthMessage

        controller.refreshPermissions()
        #expect(!controller.viewModel.isAutomaticTranslationEnabled)
        #expect(controller.session?.isBridgeActive != true)
        #expect(controller.configuration.autoTranslateEnabled)
        #expect(controller.viewModel.healthMessage == healthBefore)
        #expect(controller.viewModel.status != .missingPermission)
        await controller.stop()
    }

    @Test
    func openingSettingsRefreshesPermissionWithoutOverridingManualOffOrStoppedState() async throws {
        let denied = PermissionSnapshot(accessibilityTrusted: false, screenCaptureAuthorized: false,
                                        secureInputEnabled: false, sessionLocked: false)
        let permission = FakePermissionController(snapshot: denied)
        let monitor = FakeWindowMonitor()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    autoTranslateEnabled: false, backend: .local, localModel: "local-test")),
                permission: permission, monitor: monitor
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        permission.update(.allGranted)
        controller.showSettings()
        #expect(controller.viewModel.permissionSnapshot == .allGranted)
        #expect(controller.viewModel.canEnableAutomaticTranslation)
        #expect(!controller.viewModel.isAutomaticTranslationEnabled)
        #expect(monitor.startCount == 0)
        await controller.stop()
        permission.update(denied)
        controller.refreshPermissions()
        #expect(controller.viewModel.permissionSnapshot == .allGranted)
        #expect(monitor.startCount == 0)
    }

    @Test
    func savingAPIKeyHealthChecksDraftBeforeKeychainWrite() async throws {
        let store = RecordingConfigurationStore()
        let credentials = RecordingCredentialStore(value: nil)
        let draftFactory = StubBackendFactory(health: BackendHealth(status: .healthy, message: "ok"))
        let components = makeComponents(
            store: store,
            credentials: credentials,
            backendFactory: draftFactory
        )
        let controller = ApplicationController(paths: try RuntimePaths(validatingRoot: temporaryRoot()), components: components)
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        try await controller.saveAPIKey("  draft-key  ")

        #expect(draftFactory.healthCredentials == ["draft-key"])
        #expect(credentials.savedValues == ["draft-key"])
        #expect(controller.viewModel.keyConfigured)
        #expect(controller.configuration.deepSeekAPIKeyConfigured)
        #expect(!controller.viewModel.keyDraft.contains("draft-key"))
        #expect(!controller.viewModel.showsKeyEntry)
        #expect(controller.configuration.deepSeekModel == AppConfiguration.defaultDeepSeekModel)
    }

    @Test
    func switchingToDeepSeekDoesNotReadKeychain() async throws {
        let credentials = RecordingCredentialStore(value: "stored-key")
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    backend: .local, localModel: "test")),
                credentials: credentials
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(credentials.readCount == 0)
        #expect(!controller.viewModel.keyConfigured)

        controller.selectBackend(.deepSeekCloud)
        await waitForStartupHealthCheck(controller)

        #expect(credentials.readCount == 0)
        #expect(controller.viewModel.selectedBackend == .deepSeekCloud)
        #expect(!controller.viewModel.keyConfigured)
        #expect(controller.viewModel.showsKeyEntry)
        #expect(!controller.viewModel.isReplacingKey)
        #expect(controller.viewModel.keyDraft == "")
        #expect(controller.modelIdentifier == AppConfiguration.defaultDeepSeekModel)
        await controller.stop()
    }

    @Test
    func switchingToDeepSeekUsesPersistedConfiguredFlagWithoutReading() async throws {
        let credentials = RecordingCredentialStore(value: "stored-key")
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    backend: .local, localModel: "test", deepSeekAPIKeyConfigured: true)),
                credentials: credentials
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(credentials.readCount == 0)
        #expect(controller.viewModel.keyConfigured)

        controller.selectBackend(.deepSeekCloud)

        #expect(credentials.readCount == 0)
        #expect(controller.viewModel.selectedBackend == .deepSeekCloud)
        #expect(controller.viewModel.keyConfigured)
        #expect(!controller.viewModel.showsKeyEntry)
        #expect(!controller.viewModel.isReplacingKey)
        #expect(controller.viewModel.keyDraft == "")
        await controller.stop()
    }

    @Test
    func setDeepSeekModelDoesNotReadKeychain() async throws {
        let credentials = RecordingCredentialStore(value: "stored-key")
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    backend: .local, localModel: "test", deepSeekAPIKeyConfigured: true)),
                credentials: credentials
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.selectBackend(.deepSeekCloud)
        controller.viewModel.availableModels = ["deepseek-flash"]
        controller.setDeepSeekModel("deepseek-v4-pro")
        #expect(credentials.readCount == 0)
        #expect(controller.configuration.deepSeekModel == "deepseek-flash")
        #expect(controller.viewModel.deepSeekModel == "deepseek-flash")
        await controller.stop()
    }

    @Test
    func openingSettingsDoesNotReadKeychain() async throws {
        let credentials = RecordingCredentialStore(value: "stored-key")
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    backend: .local, localModel: "test", deepSeekAPIKeyConfigured: true)),
                credentials: credentials
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.showSettings()
        #expect(credentials.readCount == 0)
        #expect(controller.viewModel.keyConfigured)
        await controller.stop()
    }

    @Test
    func deepSeekHealthCheckReadsKeychainAndMigratesConfiguredFlag() async throws {
        let store = RecordingConfigurationStore()
        let credentials = RecordingCredentialStore(value: "stored-key")
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, credentials: credentials)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(credentials.readCount == 1)
        #expect(controller.configuration.deepSeekAPIKeyConfigured)
        #expect(controller.viewModel.keyConfigured)
        try await controller.persistence.flush()
        #expect(await store.saved.last?.deepSeekAPIKeyConfigured == true)
        await controller.stop()
    }

    @Test
    func testConnectionAfterSwitchingToDeepSeekReadsKeychain() async throws {
        let credentials = RecordingCredentialStore(value: "stored-key")
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    backend: .local, localModel: "test")),
                credentials: credentials
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.selectBackend(.deepSeekCloud)
        #expect(credentials.readCount == 0)
        #expect(!controller.viewModel.keyConfigured)
        #expect(controller.viewModel.canTestConnection)
        #expect(controller.viewModel.showsKeyEntry)
        _ = try await controller.testConnection()
        #expect(credentials.readCount == 1)
        #expect(controller.configuration.deepSeekAPIKeyConfigured)
        #expect(controller.viewModel.keyConfigured)
        await controller.stop()
    }

    @Test
    func failedDeepSeekHealthDoesNotBlockRetryWhenConfiguredFlagIsFalse() async throws {
        let credentials = RecordingCredentialStore(value: "stored-key")
        let factory = StubBackendFactory(health: BackendHealth(status: .unavailable, message: "down"))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    backend: .local, localModel: "test")),
                credentials: credentials,
                backendFactory: factory
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.selectBackend(.deepSeekCloud)
        #expect(!controller.viewModel.keyConfigured)
        #expect(controller.viewModel.canTestConnection)
        _ = try await controller.testConnection()
        #expect(credentials.readCount == 1)
        #expect(!controller.configuration.deepSeekAPIKeyConfigured)
        #expect(controller.viewModel.canTestConnection)
        _ = try await controller.testConnection()
        #expect(credentials.readCount == 2)
        #expect(!controller.configuration.deepSeekAPIKeyConfigured)
        await controller.stop()
    }

    @Test
    func testConnectionDoesNotPermanentlyStopOverlayWhileAutomaticTranslationIsOn() async throws {
        let monitor = FakeWindowMonitor()
        let overlay = FakeOverlay()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    autoTranslateEnabled: true, deepSeekAPIKeyConfigured: true)),
                credentials: RecordingCredentialStore(value: "stored-key"),
                monitor: monitor,
                overlay: overlay
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(controller.session?.isRunning == true)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        let startCount = monitor.startCount
        let hideCount = overlay.hideCount

        _ = try await controller.testConnection()

        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        #expect(controller.configuration.autoTranslateEnabled)
        #expect(controller.session?.isRunning == true)
        #expect(monitor.startCount == startCount)
        #expect(overlay.hideCount == hideCount)
        await controller.stop()
    }

    @Test
    func testConnectionAfterSwitchKeepsOnlyFlashAndOverlayRunning() async throws {
        let factory = RecordingModelBackendFactory(healthResults: [
            BackendHealth(status: .healthy, message: "ok", availableModels: ["model-b"])
        ])
        let credentials = RecordingCredentialStore(value: "stored-key")
        let monitor = FakeWindowMonitor()
        let overlay = FakeOverlay()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(
                    backend: .local,
                    localModel: "test",
                    deepSeekModel: "model-a",
                    deepSeekAPIKeyConfigured: true
                )),
                credentials: credentials,
                backendFactory: factory,
                monitor: monitor,
                overlay: overlay
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.selectBackend(.deepSeekCloud)
        #expect(credentials.readCount == 0)
        #expect(controller.session?.configuredModel == "deepseek-flash")
        #expect(factory.madeDeepSeekModels.last == "deepseek-flash")

        controller.configuration.autoTranslateEnabled = true
        controller.viewModel.isAutomaticTranslationEnabled = true
        controller.viewModel.backendReady = true
        controller.session?.setBridgeActive(true)
        controller.session?.start()
        #expect(controller.session?.isRunning == true)
        #expect(controller.session?.isBridgeActive == true)

        _ = try await controller.testConnection()

        #expect(controller.configuration.deepSeekModel == "deepseek-flash")
        #expect(controller.viewModel.deepSeekModel == "deepseek-flash")
        #expect(controller.session?.configuredModel == "deepseek-flash")
        #expect(factory.madeDeepSeekModels.last == "deepseek-flash")
        #expect(!controller.viewModel.availableModels.contains("model-b"))
        #expect(controller.session?.isRunning == true)
        #expect(controller.session?.isBridgeActive == true)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        #expect(credentials.readCount == 1)
        await controller.stop()
    }

    @Test
    func savingAndDeletingAPIKeyUpdatesConfiguredFlagWithoutStoringSecret() async throws {
        let store = RecordingConfigurationStore()
        let credentials = RecordingCredentialStore(value: nil)
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, credentials: credentials)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        try await controller.saveAPIKey("draft-key")
        #expect(controller.configuration.deepSeekAPIKeyConfigured)
        #expect(controller.viewModel.keyConfigured)
        try await controller.persistence.flush()
        #expect(await store.saved.last?.deepSeekAPIKeyConfigured == true)
        let encoded = try JSONEncoder().encode(controller.configuration)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["apiKey"] == nil)
        #expect(object["deepSeekAPIKey"] == nil)
        #expect(object["deepSeekAPIKeyConfigured"] as? Bool == true)

        try await controller.deleteAPIKey()
        #expect(!controller.configuration.deepSeekAPIKeyConfigured)
        #expect(!controller.viewModel.keyConfigured)
        try await controller.persistence.flush()
        #expect(await store.saved.last?.deepSeekAPIKeyConfigured == false)
        await controller.stop()
    }

    @Test
    func setDeepSeekModelPersistsIdentifierAndKeepsKeyOutOfConfig() async throws {
        let store = RecordingConfigurationStore()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, credentials: RecordingCredentialStore(value: "stored-key"))
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.viewModel.availableModels = ["deepseek-flash"]
        controller.setDeepSeekModel("deepseek-v4-pro")
        #expect(controller.configuration.deepSeekModel == "deepseek-flash")
        #expect(controller.viewModel.deepSeekModel == "deepseek-flash")
        #expect(controller.modelIdentifier == "deepseek-flash")
        try await controller.persistence.flush()
        let saved = await store.saved.last
        #expect(saved?.deepSeekModel == "deepseek-flash")
        let encoded = try JSONEncoder().encode(controller.configuration)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["apiKey"] == nil)
        #expect(object["deepSeekModel"] as? String == "deepseek-flash")
        await controller.stop()
    }

    @Test
    func unhealthyDraftNeverWritesKeychain() async throws {
        let credentials = RecordingCredentialStore(value: nil)
        let factory = StubBackendFactory(health: BackendHealth(status: .unavailable, message: "Bearer sk-secret-123"))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(credentials: credentials, backendFactory: factory)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        do {
            try await controller.saveAPIKey("draft-key")
            Issue.record("unhealthy key must fail")
        } catch {
            #expect(credentials.savedValues.isEmpty)
            #expect(!controller.viewModel.keyConfigured)
        }
    }

    @Test
    func backendSwitchStopsSessionAndNeverFallsBack() async throws {
        let coordinator = FakeCoordinator()
        let monitor = FakeWindowMonitor()
        let overlay = FakeOverlay()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                backendFactory: StubBackendFactory(health: BackendHealth(status: .healthy, message: "ok")),
                monitor: monitor,
                overlay: overlay,
                coordinator: coordinator
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.viewModel.permissionSnapshot = .allGranted
        controller.viewModel.backendReady = true
        controller.viewModel.keyConfigured = true
        controller.viewModel.setAutomaticTranslation(true)
        controller.selectBackend(.local)

        #expect(monitor.stopCount >= 1)
        #expect(overlay.hideCount >= 1)
        #expect(await coordinator.selectedKinds == [])
    }

    @Test
    func automaticTranslationWaitsForHealthyBackendBeforeStartingMonitor() async throws {
        let monitor = FakeWindowMonitor()
        let factory = StubBackendFactory(health: BackendHealth(status: .unavailable, message: "unsafe"))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(backendFactory: factory, monitor: monitor)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.viewModel.permissionSnapshot = .allGranted
        controller.viewModel.keyConfigured = true
        controller.viewModel.backendReady = true

        controller.setAutomaticTranslation(true)
        try await waitForCapture { controller.automaticEnableTask == nil }

        #expect(monitor.startCount == 0)
        #expect(!controller.viewModel.isAutomaticTranslationEnabled)
        await controller.stop()
    }

    @Test
    func unhealthyStartupRetriesUntilBackendRecoversThenStarts() async throws {
        // A cold local backend flunks the startup health check; the retry
        // loop must keep trying and auto-start the session once healthy.
        let gate = HealthCheckGate()
        let monitor = FakeWindowMonitor()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true, backend: .local, localModel: "test",
            translatedBundleIDs: ["qa.editor"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, backendFactory: GatedBackendFactory(gate: gate), monitor: monitor)
        )
        controller.backendRetryInterval = 0.05
        try await controller.start()
        await gate.release(BackendHealth(status: .unavailable, message: "cold"))
        await waitForStartupHealthCheck(controller)
        #expect(monitor.startCount == 0)
        try await Task.sleep(for: .milliseconds(250))
        #expect(monitor.startCount == 0)
        await         gate.release(BackendHealth(status: .healthy, message: "ok"))
        try await waitForCapture(timeout: 5) { monitor.startCount == 1 }
        #expect(monitor.startCount == 1)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        await controller.stop()
    }

    @Test
    func transientEnableFailureKeepsIntentAndRetriesUntilStarted() async throws {
        // Toggling translation on while the backend is momentarily down must
        // not erase the saved preference: intent stays on, and the retry
        // loop completes the enable once the backend recovers.
        let gate = HealthCheckGate()
        let monitor = FakeWindowMonitor()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: false, backend: .local, localModel: "test",
            translatedBundleIDs: ["qa.editor"]))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, backendFactory: GatedBackendFactory(gate: gate), monitor: monitor)
        )
        controller.backendRetryInterval = 0.05
        try await controller.start()
        await gate.release(BackendHealth(status: .healthy, message: "ok"))
        await waitForStartupHealthCheck(controller)
        #expect(monitor.startCount == 0)

        // Backend goes cold right before the user enables translation.
        await gate.release(BackendHealth(status: .unavailable, message: "cold"))
        controller.setAutomaticTranslation(true)
        // The failure path is the only place that restores the saved intent.
        try await waitForCapture(timeout: 5) { controller.configuration.autoTranslateEnabled }
        #expect(!controller.viewModel.isAutomaticTranslationEnabled)
        #expect(controller.configuration.autoTranslateEnabled)
        #expect(monitor.startCount == 0)

        // Backend recovers: the retry loop completes the enable on its own.
        await gate.release(BackendHealth(status: .healthy, message: "ok"))
        try await waitForCapture(timeout: 5) { monitor.startCount == 1 }
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        #expect(controller.configuration.autoTranslateEnabled)
        await controller.stop()
    }

    @Test
    func currentRevisionOutputReachesOverlayAndStaleCaptureDoesNot() async throws {
        let monitor = FakeWindowMonitor()
        let capture = SingleRegionCapturePipeline()
        let overlay = FakeOverlay()
        let schedulerBox = SchedulerBox()
        let components = makeComponents(
            monitor: monitor,
            overlay: overlay,
            capture: capture,
            schedulerBox: schedulerBox
        )
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: components
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.viewModel.permissionSnapshot = .allGranted
        controller.viewModel.backendReady = true
        controller.viewModel.keyConfigured = true
        controller.viewModel.isAutomaticTranslationEnabled = true
        controller.session?.configure(
            backends: [StubBackend(kind: .deepSeekCloud)],
            backend: .deepSeekCloud,
            model: "deepseek-flash",
            visionFallbackEnabled: false
        )
        controller.session?.start()

        let descriptor = ActiveWindowDescriptor(
            pid: 42,
            bundleIdentifier: "com.example.editor",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 11
        )
        monitor.emit(descriptor)
        try await waitForCapture { schedulerBox.value?.submitCount == 1 }
        #expect(schedulerBox.value?.submitCount == 1)
        let region = TextRegion(
            id: UUID(),
            sourceText: "hello",
            screenFrame: CGRect(x: 20, y: 20, width: 80, height: 20),
            confidence: 1,
            source: .accessibility,
            windowRevision: 11
        )
        schedulerBox.emit(EngineOutput(
            windowRevision: 11,
            translations: [RenderedTranslation(region: region, text: "你好")],
            metrics: EngineMetrics(inputRegionCount: 1, eligibleRegionCount: 1, cacheHitCount: 0, batchCount: 1, translatedRegionCount: 1, durationMilliseconds: 1, status: .success)
        ))
        #expect(overlay.lastRevision == 11)
        #expect(overlay.lastTranslations.first?.text == "你好")

        schedulerBox.emit(EngineOutput(
            windowRevision: 10,
            translations: [RenderedTranslation(region: region, text: "旧")],
            metrics: EngineMetrics(inputRegionCount: 1, eligibleRegionCount: 1, cacheHitCount: 0, batchCount: 1, translatedRegionCount: 1, durationMilliseconds: 1, status: .success)
        ))
        #expect(overlay.lastTranslations.first?.text == "你好")
    }

    @Test
    func missingOrProtectedWindowKeepsAnEnabledSessionListening() async throws {
        let monitor = FakeWindowMonitor()
        let overlay = FakeOverlay()
        let logger = RecordingLogger()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                monitor: monitor,
                overlay: overlay,
                capture: CaptureErrorPipeline(error: .protected(.protectedWindow)),
                logger: logger
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()

        monitor.emit(nil)
        #expect(controller.viewModel.status == MenuBarStatus.listening)

        monitor.emit(ActiveWindowDescriptor(
            pid: 42,
            bundleIdentifier: "com.example.protected",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 1
        ))
        try await waitForCapture { logger.records.contains { $0.0 == "capture_protected" } }

        #expect(controller.viewModel.status == MenuBarStatus.listening)
        #expect(overlay.hideCount >= 2)
        await controller.stop()
    }

    @Test
    func staleCaptureFailureCannotOverwriteTheCurrentWindowStatus() async throws {
        let monitor = FakeWindowMonitor()
        let capture = StaleFailureCapturePipeline()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(monitor: monitor, capture: capture)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()

        monitor.emit(ActiveWindowDescriptor(
            pid: 42,
            bundleIdentifier: "com.example.first",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 1
        ))
        await capture.waitUntilFirstCaptureStarts()
        monitor.emit(ActiveWindowDescriptor(
            pid: 43,
            bundleIdentifier: "com.example.second",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 2
        ))
        try await Task.sleep(for: .milliseconds(20))
        await capture.releaseFirstFailure()
        try await Task.sleep(for: .milliseconds(20))

        #expect(controller.viewModel.status == .listening)
        await controller.stop()
    }

    @Test
    func unversionedEngineStateCannotOverwriteSessionStatus() async throws {
        let eventBox = EngineEventBox()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(engineEventBox: eventBox)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()

        eventBox.emit(.stateChanged(.backendError))
        try await Task.sleep(for: .milliseconds(20))

        #expect(controller.viewModel.status == .listening)
        await controller.stop()
    }

    @Test
    func currentCaptureSetsTranslatingBeforeSchedulerSubmission() async throws {
        let monitor = FakeWindowMonitor()
        let schedulerBox = SchedulerBox()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                monitor: monitor,
                capture: SingleRegionCapturePipeline(),
                schedulerBox: schedulerBox
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()

        monitor.emit(ActiveWindowDescriptor(
            pid: 42,
            bundleIdentifier: "com.example.editor",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 3
        ))

        try await waitForCapture { schedulerBox.value?.submitCount == 1 }
        #expect(schedulerBox.value?.submitCount == 1)
        #expect(controller.viewModel.status == .translating)
        await controller.stop()
    }

    @Test
    func healthyAutomaticTranslationStartsMonitorAfterRecheck() async throws {
        let monitor = FakeWindowMonitor()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(monitor: monitor)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.viewModel.permissionSnapshot = .allGranted
        controller.viewModel.keyConfigured = true
        controller.viewModel.backendReady = true

        controller.setAutomaticTranslation(true)
        try await waitForCapture {
            controller.automaticEnableTask == nil
                && monitor.startCount == 1
                && controller.viewModel.isAutomaticTranslationEnabled
        }

        #expect(monitor.startCount == 1)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        await controller.stop()
    }

    @Test
    func localEndpointValidationRejectsRemoteAndKeepsPreviousConfiguration() async throws {
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents()
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let previousURL = controller.configuration.localBaseURL

        controller.setLocalConfiguration(baseURL: "https://example.com/v1", model: "remote")

        #expect(controller.configuration.localBaseURL == previousURL)
        #expect(controller.viewModel.healthMessage == ApplicationActionError.localEndpointInvalid.uiSafeDescription)
    }

    @Test
    func disablingAutomaticTranslationCancelsAndHidesOverlay() async throws {
        let monitor = FakeWindowMonitor()
        let overlay = FakeOverlay()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(monitor: monitor, overlay: overlay)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.viewModel.isAutomaticTranslationEnabled = true
        controller.setAutomaticTranslation(false)

        #expect(monitor.stopCount >= 1)
        #expect(overlay.hideCount >= 1)
        #expect(!controller.viewModel.isAutomaticTranslationEnabled)
    }

    @Test
    func gracefulStopPreservesPreferenceAndReleasesRuntimeCallbacks() async throws {
        let persisted = AppConfiguration(autoTranslateEnabled: true)
        let statusItem = FakeStatusItem()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: persisted),
                credentials: RecordingCredentialStore(value: "stored-key"),
                statusItem: statusItem
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        await controller.stop()

        #expect(controller.configuration.autoTranslateEnabled)
        #expect(!controller.viewModel.isAutomaticTranslationEnabled)
        #expect(controller.callbackBox == nil)
        #expect(statusItem.stopCount == 1)
    }

    @Test
    func captureFailureUsesSafeStatusAndMetadataOnlyLog() async throws {
        let monitor = FakeWindowMonitor()
        let logger = RecordingLogger()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                monitor: monitor,
                capture: FailingCapturePipeline(),
                logger: logger
            )
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.session?.start()
        monitor.emit(ActiveWindowDescriptor(
            pid: 42,
            bundleIdentifier: "com.example.foreign",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 1
        ))

        try await waitForCapture { controller.viewModel.status == .error }
        #expect(controller.viewModel.status == .error)
        #expect(logger.records.allSatisfy { !$0.1.values.contains { $0.contains("secret") } })
        await controller.stop()
    }

    @Test
    func settingsRequestedBeforeStartupUsesExistingControllerAndSurvivesReopen() async throws {
        let statusItem = FakeStatusItem()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(statusItem: statusItem)
        )
        controller.showSettings()
        #expect(statusItem.showSettingsCount == 0)
        try await controller.start()
        #expect(statusItem.showSettingsCount == 1)
        let model = controller.viewModel
        controller.showSettings()
        #expect(statusItem.showSettingsCount == 2)
        #expect(controller.viewModel === model)
        var quitCount = 0
        let delegate = DesktopApplicationDelegate(controller: controller, onQuit: { quitCount += 1 })
        #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
        let handled = delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false)
        #expect(handled)
        #expect(statusItem.showSettingsCount == 3)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(quitCount == 1)
        await controller.stop()
        #expect(statusItem.stopCount == 1)
    }

    @Test(arguments: [true, false])
    func selectedApplicationsPersistAndReconfigureWithoutChangingAutomaticPreference(enabled: Bool) async throws {
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: enabled, backend: .local, localModel: "test"))
        let monitor = FakeWindowMonitor()
        let schedulers = SchedulerBox()
        let controller = ApplicationController(paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, monitor: monitor, capture: SingleRegionCapturePipeline(), schedulerBox: schedulers))
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let originalScheduler = schedulers.value
        let editor = TranslatedApplication(bundleIdentifier: "qa.editor", displayName: "Editor")
        controller.addApplications([editor, editor, TranslatedApplication(bundleIdentifier: "qa.chat", displayName: "Chat"),
            TranslatedApplication(bundleIdentifier: "", displayName: "Invalid"),
            TranslatedApplication(bundleIdentifier: "bad/id", displayName: "Invalid"),
            TranslatedApplication(bundleIdentifier: "com.maodashu.global-translator", displayName: "Self")])
        #expect(controller.configuration.translatedBundleIDs == ["qa.editor", "qa.chat"])
        #expect(controller.viewModel.translatedApplications.map(\.displayName) == ["Editor", "Chat"])
        #expect(controller.configuration.autoTranslateEnabled == enabled)
        #expect(controller.viewModel.isAutomaticTranslationEnabled == enabled)
        #expect(controller.session?.isRunning == enabled)
        #expect(schedulers.value !== originalScheduler)
        controller.removeTranslationApplication(bundleIdentifier: "qa.editor")
        #expect(controller.configuration.translatedBundleIDs == ["qa.chat"])
        #expect(controller.session?.isRunning == enabled)
        if enabled {
            monitor.emit(ActiveWindowDescriptor(pid: 42, bundleIdentifier: "qa.editor", frame: CGRect(x: 0, y: 0, width: 800, height: 600), revision: 1))
            try await waitForCapture { schedulers.value?.submitCount == 1 }
            #expect(schedulers.value?.submitCount == 1)
        }
        try await controller.persistence.flush()
        #expect(await store.saved.last?.translatedBundleIDs == ["qa.chat"])
        #expect(await store.saved.last?.autoTranslateEnabled == enabled)
        await controller.stop()
    }

    @Test
    func localURLChangeDirectTestConnectionUsesNewEndpointAndRejectsInvalidURL() async throws {
        let factory = URLRecordingBackendFactory()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            backend: .local,
            localBaseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            localModel: "qwen3:8b"
        ))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, backendFactory: factory)
        )
        controller.extensionBridgePort = 0
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        // Edit localBaseURL without clicking Apply, then click Test Connection directly.
        controller.viewModel.localBaseURL = "http://127.0.0.1:11435/v1"
        await controller.viewModel.testConnection()

        #expect(factory.checkedLocalURLs.last == "http://127.0.0.1:11435/v1")
        #expect(controller.configuration.localBaseURL.absoluteString == "http://127.0.0.1:11435/v1")
        #expect(controller.viewModel.backendReady)

        // Invalid remote URL must fail immediately without testing the previous valid endpoint.
        let checksBeforeInvalid = factory.checkedLocalURLs.count
        controller.viewModel.localBaseURL = "https://remote.example.com/v1"
        await controller.viewModel.testConnection()

        #expect(factory.checkedLocalURLs.count == checksBeforeInvalid)
        #expect(controller.configuration.localBaseURL.absoluteString == "http://127.0.0.1:11435/v1")
        #expect(!controller.viewModel.backendReady)
        #expect(controller.viewModel.connectionTest == .failed("请使用本机回环服务地址"))
        await controller.stop()
    }

    @Test
    func switchingValidatedLocalModelPreservesReadinessAndAutomaticTranslation() async throws {
        let models = ["qwen3:8b", "llama3.2:latest"]
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: true,
            backend: .local,
            localModel: "qwen3:8b",
            translatedBundleIDs: ["qa.editor"]
        ))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: store,
                backendFactory: StubBackendFactory(health: BackendHealth(
                    status: .healthy,
                    message: "本地后端已就绪",
                    availableModels: models
                ))
            )
        )
        controller.extensionBridgePort = 0
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(controller.viewModel.backendReady)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        #expect(controller.session?.isRunning == true)
        #expect(controller.session?.isBridgeActive == true)

        let revisionBefore = controller.bridgeCacheRevision
        controller.viewModel.localModel = "llama3.2:latest"
        controller.viewModel.commitLocalConfiguration()

        #expect(controller.viewModel.backendReady)
        #expect(controller.viewModel.isAutomaticTranslationEnabled)
        #expect(controller.configuration.autoTranslateEnabled)
        #expect(controller.configuration.localModel == "llama3.2:latest")
        #expect(controller.session?.configuredModel == "llama3.2:latest")
        #expect(controller.session?.isRunning == true)
        #expect(controller.session?.isBridgeActive == true)
        #expect(controller.bridgeCacheRevision == revisionBefore + 1)
        #expect(controller.viewModel.actionFeedbackMessage == "已切换本地模型")

        // Switching to a model outside the validated catalog resets readiness and disables auto-translate.
        controller.viewModel.localModel = "unverified:7b"
        controller.viewModel.commitLocalConfiguration()
        #expect(!controller.viewModel.backendReady)
        #expect(!controller.viewModel.isAutomaticTranslationEnabled)
        await controller.stop()
    }

    @Test
    func staleAsyncTestConnectionDoesNotOverwriteSwitchedBackend() async throws {
        let gate = ManualCallHealthGate()
        let factory = SecondCallGatedBackendFactory(gate: gate)
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(backend: .deepSeekCloud)),
                backendFactory: factory
            )
        )
        controller.extensionBridgePort = 0
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        let testTask = Task { await controller.viewModel.testConnection() }
        await gate.waitUntilStarted()
        controller.viewModel.selectBackend(.local)
        await gate.release(BackendHealth(
            status: .healthy,
            message: "DeepSeek 后端已就绪",
            availableModels: ["deepseek-flash"]
        ))
        await testTask.value

        #expect(controller.viewModel.selectedBackend == .local)
        #expect(!controller.viewModel.backendReady)
        #expect(controller.viewModel.availableModels.isEmpty)
        await controller.stop()
    }

    @Test
    func hotkeyRecordingRequiresTranslationTabAndVisibleSettingsPanel() async throws {
        let statusItem = InteractiveStatusItem()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: ApplicationControllerComponents(
                configurationStore: RecordingConfigurationStore(),
                credentialStore: RecordingCredentialStore(value: nil),
                permissionController: FakePermissionController(snapshot: .allGranted),
                backendFactory: StubBackendFactory(health: BackendHealth(status: .healthy, message: "ok")),
                monitorFactory: { _ in FakeWindowMonitor() },
                capturePipelineFactory: { _ in FakeCapturePipeline() },
                statusItemFactory: { _ in statusItem },
                overlayFactory: { FakeOverlay() },
                coordinatorFactory: { _, _ in FakeCoordinator() },
                schedulerFactory: { _, output, state in FakeScheduler(output: output, state: state) },
                logger: RecordingLogger()
            )
        )
        controller.extensionBridgePort = 0
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        let originalHotkey = controller.configuration.screenshotTranslateHotkey
        let pasteEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "v",
            charactersIgnoringModifiers: "v",
            isARepeat: false,
            keyCode: 9
        ))

        // Hidden panel must not swallow ⌘V or record it.
        statusItem.isDropdownVisible = false
        controller.beginScreenshotHotkeyRecording()
        #expect(!controller.handleScreenshotHotkeyRecording(pasteEvent))
        #expect(!controller.viewModel.isRecordingScreenshotHotkey)
        #expect(controller.configuration.screenshotTranslateHotkey == originalHotkey)

        // Switching to another tab cancels recording and does not consume keystrokes.
        statusItem.isDropdownVisible = true
        controller.viewModel.selectedTab = .translation
        controller.beginScreenshotHotkeyRecording()
        controller.viewModel.selectedTab = .backend
        #expect(!controller.viewModel.isRecordingScreenshotHotkey)
        #expect(!controller.handleScreenshotHotkeyRecording(pasteEvent))
        #expect(controller.configuration.screenshotTranslateHotkey == originalHotkey)

        // Visible panel on translation tab records a valid shortcut.
        controller.viewModel.selectedTab = .translation
        controller.beginScreenshotHotkeyRecording()
        let validEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ))
        #expect(controller.handleScreenshotHotkeyRecording(validEvent))
        #expect(!controller.viewModel.isRecordingScreenshotHotkey)
        #expect(controller.configuration.screenshotTranslateHotkey.keyCode == 0)

        // Confirmation dialogs bridge to status item modal protection.
        controller.viewModel.keyConfigured = true
        controller.viewModel.requestDeleteKey()
        controller.viewModel.cancelDeleteKey()
        #expect(statusItem.beginModalPickerCount == 1)
        #expect(statusItem.endModalPickerCount == 1)
        await controller.stop()
    }

    @Test
    func addCurrentAppTranslationFallsBackToLastExternalAppAndShowsFeedback() async throws {
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents()
        )
        controller.extensionBridgePort = 0
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        controller.addCurrentAppCandidate(nil)
        #expect(controller.viewModel.actionFeedbackMessage?.contains("未检测到可添加的前台应用") == true)

        // Own process / own bundle ID must never overwrite lastExternalActiveBundleID.
        controller.recordExternalActiveApplication(
            bundleID: "com.maodashu.global-translator",
            displayName: "Global Translator",
            pid: getpid() + 10
        )
        #expect(controller.lastExternalActiveBundleID != "com.maodashu.global-translator")

        controller.recordExternalActiveApplication(
            bundleID: "com.example.notes",
            displayName: "Notes",
            pid: getpid() + 20
        )
        #expect(controller.lastExternalActiveBundleID == "com.example.notes")

        let notes = TranslatedApplication(bundleIdentifier: "com.example.notes", displayName: "Notes")
        controller.addCurrentAppCandidate(notes)
        #expect(controller.configuration.translatedBundleIDs.contains("com.example.notes"))
        #expect(controller.viewModel.actionFeedbackMessage == "已添加「Notes」")

        controller.addCurrentAppCandidate(notes)
        #expect(controller.viewModel.actionFeedbackMessage == "「Notes」已在翻译列表中")
        await controller.stop()
    }

    @Test
    func openLogsFallsBackToDirectoryAndReportsFailureFeedback() async throws {
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents()
        )
        controller.extensionBridgePort = 0
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        var revealed: [[URL]] = []
        var openedDirs: [URL] = []
        var allowDirectoryOpen = true
        controller.revealLogFilesInFinder = { revealed.append($0) }
        controller.openLogDirectoryInFinder = { url in
            openedDirs.append(url)
            return allowDirectoryOpen
        }

        // Remove log file to exercise directory fallback.
        try? FileManager.default.removeItem(at: controller.paths.logURL)
        controller.openLogs()
        #expect(revealed.isEmpty)
        #expect(openedDirs == [controller.paths.logsDirectory])

        allowDirectoryOpen = false
        controller.openLogs()
        #expect(controller.viewModel.actionFeedbackMessage == "无法打开日志目录，请检查文件权限")

        // When log file exists, reveals it directly.
        try Data("line".utf8).write(to: controller.paths.logURL)
        controller.openLogs()
        #expect(revealed == [[controller.paths.logURL]])
        await controller.stop()
    }

    @Test
    func quitIsIdempotentAcrossRepeatedCallsAndDelegateTerminate() async throws {
        var quitCalls = 0
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(),
            onQuit: { quitCalls += 1 }
        )
        controller.extensionBridgePort = 0
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        controller.quit()
        controller.quit()
        try await waitForCapture { quitCalls == 1 && !controller.started }
        try await Task.sleep(for: .milliseconds(30))
        #expect(quitCalls == 1)
        #expect(controller.isQuitting)

        var delegateQuits = 0
        let delegate = DesktopApplicationDelegate(controller: controller, onQuit: { delegateQuits += 1 })
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(delegateQuits == 1)
    }

    @Test
    func realTimeProtectionObserverHidesOverlayImmediatelyAndClearsOnStop() async throws {
        let permission = ObservablePermissionController(snapshot: .allGranted)
        let overlay = FakeOverlay()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: ApplicationControllerComponents(
                configurationStore: RecordingConfigurationStore(),
                credentialStore: RecordingCredentialStore(value: nil),
                permissionController: permission,
                backendFactory: StubBackendFactory(health: BackendHealth(status: .healthy, message: "ok")),
                monitorFactory: { _ in FakeWindowMonitor() },
                capturePipelineFactory: { _ in FakeCapturePipeline() },
                statusItemFactory: { _ in FakeStatusItem() },
                overlayFactory: { overlay },
                coordinatorFactory: { _, _ in FakeCoordinator() },
                schedulerFactory: { _, output, state in FakeScheduler(output: output, state: state) },
                logger: RecordingLogger()
            )
        )
        controller.extensionBridgePort = 0
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(permission.hasObserver)

        let hidesBeforeLock = overlay.hideCount
        permission.triggerProtection(PermissionSnapshot(
            accessibilityTrusted: true,
            screenCaptureAuthorized: true,
            secureInputEnabled: false,
            sessionLocked: true
        ))
        try await waitForCapture { overlay.hideCount > hidesBeforeLock }
        #expect(overlay.hideCount > hidesBeforeLock)

        let hidesBeforeSecureField = overlay.hideCount
        permission.setSecureTextFieldFocused(true, snapshot: .allGranted)
        controller.refreshPermissions()
        #expect(overlay.hideCount > hidesBeforeSecureField)

        await controller.stop()
        #expect(!permission.hasObserver)
    }

    @Test
    func configurationWriteErrorLogsAndShowsActionFeedback() async throws {
        let logger = RecordingLogger()
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: ApplicationControllerComponents(
                configurationStore: FailingSaveConfigurationStore(),
                credentialStore: RecordingCredentialStore(value: nil),
                permissionController: FakePermissionController(snapshot: .allGranted),
                backendFactory: StubBackendFactory(health: BackendHealth(status: .healthy, message: "ok")),
                monitorFactory: { _ in FakeWindowMonitor() },
                capturePipelineFactory: { _ in FakeCapturePipeline() },
                statusItemFactory: { _ in FakeStatusItem() },
                overlayFactory: { FakeOverlay() },
                coordinatorFactory: { _, _ in FakeCoordinator() },
                schedulerFactory: { _, output, state in FakeScheduler(output: output, state: state) },
                logger: logger
            )
        )
        controller.extensionBridgePort = 0
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        controller.setVideoTranslate(true)
        try await waitForCapture { logger.records.contains { $0.0 == "config_save_failed" } }
        #expect(logger.records.contains { $0.0 == "config_save_failed" })
        #expect(controller.viewModel.actionFeedbackMessage == "配置保存失败，请检查磁盘空间或文件权限")
        await controller.stop()
    }

    @Test
    func bridgeCacheRevisionIncrementsOnBackendModeLocalAndCacheChanges() async throws {
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(
                store: RecordingConfigurationStore(configuration: AppConfiguration(backend: .deepSeekCloud))
            )
        )
        controller.extensionBridgePort = 0
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        let initial = controller.bridgeCacheRevision

        controller.setPromptOptimizeMode(.taskInstruction)
        #expect(controller.bridgeCacheRevision == initial + 1)

        controller.selectBackend(.local)
        #expect(controller.bridgeCacheRevision == initial + 2)

        controller.setLocalConfiguration(baseURL: "http://127.0.0.1:11435/v1", model: "qwen3:8b")
        #expect(controller.bridgeCacheRevision == initial + 3)

        try await controller.clearCache()
        #expect(controller.bridgeCacheRevision == initial + 4)
        await controller.stop()
    }

    func makeComponents(
        store: RecordingConfigurationStore = RecordingConfigurationStore(),
        credentials: RecordingCredentialStore = RecordingCredentialStore(value: nil),
        permission: FakePermissionController = FakePermissionController(snapshot: .allGranted),
        backendFactory: any TranslationBackendFactory = StubBackendFactory(health: BackendHealth(status: .healthy, message: "ok")),
        ollamaLifecycle: any OllamaLifecycleControlling = NoopOllamaLifecycle(),
        monitor: FakeWindowMonitor = FakeWindowMonitor(),
        overlay: FakeOverlay = FakeOverlay(),
        overlayFactory: OverlayFactory? = nil,
        coordinator: any TranslationCoordinating = FakeCoordinator(),
        capture: any CapturePipelining = FakeCapturePipeline(),
        schedulerBox: SchedulerBox? = nil,
        engineEventBox: EngineEventBox? = nil,
        statusItem: FakeStatusItem = FakeStatusItem(),
        logger: RecordingLogger = RecordingLogger(),
        inPage: (any InPageTranslating)? = nil,
        selectedTextReader: (any SelectedTextReading)? = nil,
        selectionPopover: (any SelectionPopoverControlling)? = nil
    ) -> ApplicationControllerComponents {
        ApplicationControllerComponents(
            configurationStore: store,
            credentialStore: credentials,
            permissionController: permission,
            backendFactory: backendFactory,
            ollamaLifecycle: ollamaLifecycle,
            monitorFactory: { _ in monitor },
            capturePipelineFactory: { _ in capture },
            statusItemFactory: { _ in statusItem },
            overlayFactory: overlayFactory ?? { overlay },
            selectedTextReaderFactory: { selectedTextReader ?? NullSelectedTextReader() },
            selectionPopoverFactory: { selectionPopover ?? NullSelectionPopover() },
            selectionPointerMonitorFactory: { NullSelectionPointerMonitor() },
            coordinatorFactory: { _, eventSink in
                engineEventBox?.set(eventSink)
                return coordinator
            },
            schedulerFactory: { _, output, state in
                let scheduler = FakeScheduler(output: output, state: state)
                schedulerBox?.value = scheduler
                return scheduler
            },
            logger: logger,
            inPageFactory: { inPage }
        )
    }

    func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("gt-app-\(UUID().uuidString)", isDirectory: true)
    }

    func waitForCapture(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            await Task.yield()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitForCapture(_ condition: () async -> Bool) async throws {
        try await waitForCapture(timeout: 5, condition)
    }

    func waitForCapture(timeout: TimeInterval, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !(await condition()), ContinuousClock.now < deadline {
            await Task.yield()
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitForStartupHealthCheck(
        _ controller: ApplicationController,
        timeout: TimeInterval = 5
    ) async {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while controller.backendRefreshTask != nil, ContinuousClock.now < deadline, !Task.isCancelled {
            await Task.yield()
            if controller.backendRefreshTask == nil { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        if controller.backendRefreshTask != nil {
            Issue.record("startup backend health check did not settle")
        }
    }
}

@MainActor
struct GlobalTranslatorApplicationTests {
    @Test
    func stoppingNativeEventLoopPostsAnApplicationEventToWakeAppKit() {
        let application = FakeNSApplicationDriver()
        let loop = NSApplicationEventLoop(applicationDriver: application)

        loop.stop()

        #expect(application.stopCount == 1)
        #expect(application.postedEvents.count == 1)
        #expect(application.postedEvents.first?.type == .applicationDefined)
    }

    @Test
    func nativeEventLoopDefersToTheRealNSApplicationRunLoop() async {
        let application = FakeNSApplicationDriver()
        let loop = NSApplicationEventLoop(applicationDriver: application)

        await loop.run(onStarted: {})

        #expect(application.finishLaunchingCount == 1)
        #expect(application.runCount == 1)
    }

    @Test
    func runnerStartsWorkerBeforeControllerAndStopsLoopAfterWorkerStop() async throws {
        let worker = FakeRuntimeWorker()
        let recorder = RunnerEventRecorder()
        let controller = FakeApplicationController(recorder: recorder)
        let loop = FakeEventLoop(onRun: { worker.stop() }, recorder: recorder)
        let runner = GlobalTranslatorApplicationRunner(
            worker: worker,
            controller: controller,
            eventLoop: loop
        )

        try await runner.run()

        #expect(worker.events == ["start", "stop"])
        #expect(controller.events == ["start", "stop"])
        #expect(recorder.events == ["event-loop-run", "controller-start"])
        #expect(loop.prepareCount == 1)
        #expect(loop.runCount == 1)
        #expect(loop.stopCount == 1)
    }
}

private final class URLRecordingBackendFactory: TranslationBackendFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [String] = []

    var checkedLocalURLs: [String] {
        lock.withLock { urls }
    }

    func makeBackend(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) throws -> any TranslationBackend {
        StubBackend(kind: kind)
    }

    func healthCheck(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) async -> BackendHealth {
        if kind == .local {
            lock.withLock { urls.append(configuration.localBaseURL.absoluteString) }
        }
        return BackendHealth(status: .healthy, message: "本地后端已就绪", availableModels: ["qwen3:8b"])
    }
}

private actor ManualCallHealthGate {
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var resultWaiters: [CheckedContinuation<BackendHealth, Never>] = []
    private var pendingHealth: BackendHealth?

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    func waitForResult() async -> BackendHealth {
        started = true
        let waiters = startedWaiters
        startedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if let pendingHealth {
            self.pendingHealth = nil
            return pendingHealth
        }
        return await withCheckedContinuation { continuation in
            resultWaiters.append(continuation)
        }
    }

    func release(_ health: BackendHealth) {
        if resultWaiters.isEmpty {
            pendingHealth = health
            return
        }
        let waiters = resultWaiters
        resultWaiters.removeAll()
        waiters.forEach { $0.resume(returning: health) }
    }
}

private final class SecondCallGatedBackendFactory: TranslationBackendFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var callCount = 0
    private let gate: ManualCallHealthGate

    init(gate: ManualCallHealthGate) {
        self.gate = gate
    }

    func makeBackend(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) throws -> any TranslationBackend {
        StubBackend(kind: kind)
    }

    func healthCheck(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) async -> BackendHealth {
        let index = lock.withLock { () -> Int in
            callCount += 1
            return callCount
        }
        if index == 1 {
            return BackendHealth(status: .unavailable, message: "startup")
        }
        return await gate.waitForResult()
    }
}

@MainActor
private final class InteractiveStatusItem: StatusItemControlling {
    var isDropdownVisible = false
    private(set) var beginModalPickerCount = 0
    private(set) var endModalPickerCount = 0

    func applyStatus(_ status: MenuBarStatus) {}
    func showSettings() {}
    func beginModalPicker() { beginModalPickerCount += 1 }
    func endModalPicker(restoreFocus: Bool) { endModalPickerCount += 1 }
    func stop() {}
}

private final class ObservablePermissionController: PermissionControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var currentSnapshot: PermissionSnapshot
    private var secureFieldFocused = false
    private var observer: (@Sendable (PermissionSnapshot) -> Void)?

    init(snapshot: PermissionSnapshot) {
        self.currentSnapshot = snapshot
    }

    var snapshot: PermissionSnapshot {
        lock.withLock { currentSnapshot }
    }

    var privacyURLs: [URL] { [] }

    var isFocusedElementSecureTextField: Bool {
        lock.withLock { secureFieldFocused }
    }

    var hasObserver: Bool {
        lock.withLock { observer != nil }
    }

    func requestAccessibilityPermission() -> Bool { true }
    func requestScreenCapturePermission() -> Bool { true }

    func setProtectionStateObserver(_ observer: (@Sendable (PermissionSnapshot) -> Void)?) {
        lock.withLock { self.observer = observer }
    }

    func triggerProtection(_ snapshot: PermissionSnapshot) {
        let callback = lock.withLock { () -> (@Sendable (PermissionSnapshot) -> Void)? in
            currentSnapshot = snapshot
            return observer
        }
        callback?(snapshot)
    }

    func setSecureTextFieldFocused(_ focused: Bool, snapshot: PermissionSnapshot) {
        lock.withLock {
            secureFieldFocused = focused
            currentSnapshot = snapshot
        }
    }
}

private actor FailingSaveConfigurationStore: ConfigurationStoring {
    struct DiskFullError: Error {}

    func load() async throws -> AppConfiguration {
        AppConfiguration()
    }

    func save(_ configuration: AppConfiguration) async throws {
        throw DiskFullError()
    }
}
