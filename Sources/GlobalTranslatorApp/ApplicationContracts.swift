import AppKit
import Foundation
import GlobalTranslatorCapture
import GlobalTranslatorCore
import GlobalTranslatorEngine
import GlobalTranslatorRuntime
import GlobalTranslatorUI

public protocol ConfigurationStoring: Sendable {
    func load() async throws -> AppConfiguration
    func save(_ configuration: AppConfiguration) async throws
}

extension ConfigStore: ConfigurationStoring {}

public protocol AppRuntimeLogger: Sendable {
    func event(_ code: String, fields: [String: String])
}

public struct RuntimeLoggerAdapter: AppRuntimeLogger, Sendable {
    private let logger: RuntimeLogger

    public init(logger: RuntimeLogger) {
        self.logger = logger
    }

    public func event(_ code: String, fields: [String: String] = [:]) {
        var payload = fields
        payload["message"] = "application event"
        try? logger.write(level: "info", event: code, fields: payload)
    }
}

public struct NullAppRuntimeLogger: AppRuntimeLogger, Sendable {
    public init() {}
    public func event(_ code: String, fields: [String: String] = [:]) {}
}

public protocol TranslationBackendFactory: Sendable {
    func makeBackend(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) throws -> any TranslationBackend

    func makeBridgeBackend(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) throws -> any TranslationBackend

    func healthCheck(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) async -> BackendHealth

    func healthCheck(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring,
        includeInferenceProbe: Bool
    ) async -> BackendHealth
}

public extension TranslationBackendFactory {
    func makeBridgeBackend(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) throws -> any TranslationBackend {
        try makeBackend(kind: kind, configuration: configuration, credentials: credentials)
    }

    func healthCheck(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring,
        includeInferenceProbe _: Bool
    ) async -> BackendHealth {
        await healthCheck(kind: kind, configuration: configuration, credentials: credentials)
    }
}

/// Caches one serial local backend per factory so overlay coalescing and
/// the extension bridge share a single Ollama flight. A value-type factory
/// still shares this box when copied.
private final class LocalSerialBackendCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedURL: URL?
    private var cachedModel: String?
    private var cached: SerializingTranslationBackend?

    func backend(
        baseURL: URL,
        model: String,
        transport: any HTTPTransport
    ) throws -> SerializingTranslationBackend {
        lock.lock()
        defer { lock.unlock() }
        if let cached, cachedURL == baseURL, cachedModel == model {
            return cached
        }
        let local = try LocalOpenAIBackend(baseURL: baseURL, model: model, transport: transport)
        let serial = SerializingTranslationBackend(base: local)
        cachedURL = baseURL
        cachedModel = model
        cached = serial
        return serial
    }
}

public struct LiveTranslationBackendFactory: TranslationBackendFactory, Sendable {
    private let transport: any HTTPTransport
    private let localTransport: any HTTPTransport
    private let localSerial: LocalSerialBackendCache

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        localTransport: (any HTTPTransport)? = nil
    ) {
        self.transport = transport
        self.localTransport = localTransport ?? transport
        self.localSerial = LocalSerialBackendCache()
    }

    public func makeBackend(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) throws -> any TranslationBackend {
        switch kind {
        case .deepSeekCloud:
            return DeepSeekBackend(
                transport: transport,
                credentialStore: credentials,
                model: configuration.deepSeekModel
            )
        case .local:
            // Overlay uses a preemptive coalescer wrapping the shared serial Ollama slot.
            return CoalescingTranslationBackend(base: try localSerial.backend(
                baseURL: configuration.localBaseURL,
                model: configuration.localModel,
                transport: localTransport
            ))
        }
    }

    /// Extension-bridge requests carry distinct page chunks/tabs and must never
    /// preempt each other; connect directly to the shared serial Ollama slot.
    public func makeBridgeBackend(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) throws -> any TranslationBackend {
        switch kind {
        case .deepSeekCloud:
            return DeepSeekBackend(
                transport: transport,
                credentialStore: credentials,
                model: configuration.deepSeekModel
            )
        case .local:
            return try localSerial.backend(
                baseURL: configuration.localBaseURL,
                model: configuration.localModel,
                transport: localTransport
            )
        }
    }

    public func healthCheck(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring
    ) async -> BackendHealth {
        await healthCheck(
            kind: kind,
            configuration: configuration,
            credentials: credentials,
            includeInferenceProbe: true
        )
    }

    public func healthCheck(
        kind: BackendKind,
        configuration: AppConfiguration,
        credentials: any CredentialStoring,
        includeInferenceProbe: Bool
    ) async -> BackendHealth {
        do {
            if kind == .local && !includeInferenceProbe {
                // Lightweight `/models`-only check bypasses the global serial
                // inference lock so background retries never block 划词/截图.
                let probe = try LocalOpenAIBackend(
                    baseURL: configuration.localBaseURL,
                    model: configuration.localModel,
                    transport: localTransport
                )
                return await probe.lightweightHealthCheck()
            }
            let backend = try makeBackend(kind: kind, configuration: configuration, credentials: credentials)
            return await backend.healthCheck()
        } catch let error as EndpointValidationError {
            _ = error
            return BackendHealth(status: .invalidConfiguration, message: "Backend configuration is invalid")
        } catch {
            return BackendHealth(status: .unavailable, message: "Backend health check failed")
        }
    }
}

@MainActor
public protocol ActiveWindowMonitoring: AnyObject {
    var current: ActiveWindowDescriptor? { get }
    func setCallback(_ callback: @escaping ActiveWindowCallback)
    func start()
    func stop()
    func setVisualUpdatesEnabled(_ enabled: Bool)
    func retryCurrentWindowCapture()
}

public extension ActiveWindowMonitoring {
    func setVisualUpdatesEnabled(_ enabled: Bool) {}
    func retryCurrentWindowCapture() {}
}

@MainActor
public final class ActiveWindowMonitorAdapter: ActiveWindowMonitoring {
    private final class CallbackHolder {
        var callback: ActiveWindowCallback?
    }

    private let monitor: ActiveWindowMonitor
    private let holder: CallbackHolder

    public init(
        ownBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        translatedBundleIdentifiers: Set<String> = []
    ) {
        let holder = CallbackHolder()
        self.holder = holder
        monitor = ActiveWindowMonitor(
            ownBundleIdentifier: ownBundleIdentifier,
            translatedBundleIdentifiers: translatedBundleIdentifiers,
            callback: { descriptor in holder.callback?(descriptor) }
        )
    }

    public var current: ActiveWindowDescriptor? { monitor.current }
    public func setVisualUpdatesEnabled(_ enabled: Bool) { monitor.setVisualUpdatesEnabled(enabled) }
    public func retryCurrentWindowCapture() { monitor.retryCurrentWindowCapture() }
    public func setCallback(_ callback: @escaping ActiveWindowCallback) { holder.callback = callback }
    public func start() { monitor.start() }
    public func stop() { monitor.stop() }
}

public protocol CapturePipelining: Sendable {
    func capture(_ descriptor: ActiveWindowDescriptor) async throws -> CaptureSnapshot
}

extension CapturePipeline: CapturePipelining {}

@MainActor
public protocol StatusItemControlling: AnyObject {
    var isDropdownVisible: Bool { get }
    func applyStatus(_ status: MenuBarStatus)
    func showSettings()
    func showSettings(fromLaunch: Bool)
    func beginModalPicker()
    func endModalPicker(restoreFocus: Bool)
    func stop()
}

public extension StatusItemControlling {
    var isDropdownVisible: Bool { false }
    /// Fakes and older call sites do not need to know about launch semantics.
    func showSettings(fromLaunch: Bool) { showSettings() }
    func beginModalPicker() {}
    func endModalPicker(restoreFocus: Bool) {}
}

extension StatusItemController: StatusItemControlling {}

@MainActor
public protocol OverlayControlling: AnyObject {
    func update(translations: [RenderedTranslation], revision: UInt64)
    func hideAll()
}

extension OverlayPanelController: OverlayControlling {}

public protocol TranslationCoordinating: Sendable {
    func selectBackend(kind: BackendKind, modelIdentifier: String) async
    func clearCache() async
    func cancelPendingRequests() async
    func translate(
        snapshot: CaptureSnapshot,
        backend: BackendKind,
        modelIdentifier: String,
        visionFallbackEnabled: Bool
    ) async throws -> EngineOutput
    func completePlain(system: String, user: String, backend: BackendKind) async throws -> String
    func completePlain(
        system: String,
        user: String,
        backend: BackendKind,
        options: PlainCompletionOptions
    ) async throws -> String
    func streamPlain(
        system: String,
        user: String,
        backend: BackendKind,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String
    func streamPlain(
        system: String,
        user: String,
        backend: BackendKind,
        options: PlainCompletionOptions,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String
}

extension TranslationCoordinator: TranslationCoordinating {}

extension TranslationSession: SelectionTranslating {}

public extension TranslationCoordinating {
    func cancelPendingRequests() async {}
    func completePlain(system: String, user: String, backend: BackendKind) async throws -> String {
        throw TranslationError.invalidConfiguration("plain completion is not supported")
    }
    func completePlain(
        system: String,
        user: String,
        backend: BackendKind,
        options _: PlainCompletionOptions
    ) async throws -> String {
        try await completePlain(system: system, user: user, backend: backend)
    }
    func streamPlain(
        system: String,
        user: String,
        backend: BackendKind,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        let result = try await completePlain(system: system, user: user, backend: backend)
        if !result.isEmpty {
            await onDelta(result)
        }
        return result
    }
    func streamPlain(
        system: String,
        user: String,
        backend: BackendKind,
        options _: PlainCompletionOptions,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        try await streamPlain(system: system, user: user, backend: backend, onDelta: onDelta)
    }
}

@MainActor
public protocol TranslationScheduling: AnyObject {
    func submit(
        snapshot: CaptureSnapshot,
        backend: BackendKind,
        modelIdentifier: String,
        visionFallbackEnabled: Bool
    )
    func cancel()
}

extension RealtimeTranslationScheduler: TranslationScheduling {}

@MainActor
public final class NoopTranslationScheduler: TranslationScheduling {
    public init() {}
    public func submit(
        snapshot: CaptureSnapshot,
        backend: BackendKind,
        modelIdentifier: String,
        visionFallbackEnabled: Bool
    ) {}
    public func cancel() {}
}

@MainActor
public protocol ApplicationRuntimeWorker: AnyObject {
    var isRunning: Bool { get }
    var notifiesOnStop: Bool { get }
    func start() throws
    func stop()
}

public extension ApplicationRuntimeWorker {
    var notifiesOnStop: Bool { false }
}

@MainActor
public final class RuntimeWorkerAdapter: ApplicationRuntimeWorker {
    private let worker: RuntimeWorker

    public init(worker: RuntimeWorker) {
        self.worker = worker
    }

    public var isRunning: Bool { worker.isRunning }
    public var notifiesOnStop: Bool { true }
    public func start() throws { try worker.start() }
    public func stop() { worker.stop() }
}

@MainActor
public protocol ApplicationControlling: AnyObject {
    func start() async throws
    func stop() async
}

@MainActor
public protocol ApplicationEventLoop: AnyObject {
    func prepare()
    func run(onStarted: @escaping @MainActor @Sendable () -> Void) async
    func stop()
}

@MainActor
protocol NSApplicationDriving: AnyObject {
    func run()
    func finishLaunching()
    func stop(_ sender: Any?)
    func postEvent(_ event: NSEvent, atStart flag: Bool)
}

extension NSApplication: NSApplicationDriving {}

private final class NSApplicationDriverBox: @unchecked Sendable {
    let application: any NSApplicationDriving

    init(_ application: any NSApplicationDriving) {
        self.application = application
    }
}

@MainActor
public final class NSApplicationEventLoop: ApplicationEventLoop {
    private let application: any NSApplicationDriving
    private var prepared = false

    public init(application: NSApplication = .shared) {
        self.application = application
    }

    init(applicationDriver: any NSApplicationDriving) {
        self.application = applicationDriver
    }

    public func prepare() {
        guard !prepared else { return }
        application.finishLaunching()
        prepared = true
    }

    public func run(onStarted: @escaping @MainActor @Sendable () -> Void) async {
        prepare()
        let applicationBox = NSApplicationDriverBox(application)
        await withCheckedContinuation { continuation in
            RunLoop.main.perform {
                RunLoop.main.perform {
                    MainActor.assumeIsolated {
                        onStarted()
                    }
                }
                MainActor.assumeIsolated {
                    applicationBox.application.run()
                }
                continuation.resume()
            }
        }
    }

    public func stop() {
        application.stop(nil)
        guard let wakeEvent = NSEvent.otherEvent(
            with: .applicationDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            subtype: 0,
            data1: 0,
            data2: 0
        ) else { return }
        application.postEvent(wakeEvent, atStart: false)
    }
}

public typealias MonitorFactory = @MainActor (Set<String>) -> any ActiveWindowMonitoring
public typealias CaptureFactory = @MainActor (Set<String>) -> any CapturePipelining
public typealias StatusFactory = @MainActor (SettingsViewModel) -> any StatusItemControlling
public typealias OverlayFactory = @MainActor () -> any OverlayControlling
public typealias SelectionPopoverFactory = @MainActor () -> any SelectionPopoverControlling
public typealias SelectedTextReaderFactory = @MainActor () -> any SelectedTextReading
public typealias SelectionPointerMonitorFactory = @MainActor () -> any SelectionPointerMonitoring
public typealias RegionSelectorFactory = @MainActor () -> any RegionSelectionPresenting
public typealias RegionCapturerFactory = @MainActor () -> any RegionScreenCapturing
public typealias RegionOCRFactory = @MainActor () -> any RegionTextRecognizing
public typealias ScreenshotTranslatedImagePresenterFactory = @MainActor () -> any ScreenshotTranslatedImagePresenting
public typealias WeChatChatPresenterFactory = @MainActor () -> any WeChatChatAssistantPresenting
public typealias HotkeyRegistrarFactory = @MainActor () -> any HotkeyRegistering
public typealias CoordinatorFactory = @Sendable ([any TranslationBackend], EngineEventSink?) -> any TranslationCoordinating
public typealias SchedulerFactory = @MainActor (
    TranslationCoordinating,
    @escaping RealtimeTranslationScheduler.OutputHandler,
    @escaping RealtimeTranslationScheduler.StateHandler
) -> any TranslationScheduling

@MainActor
public struct ApplicationControllerComponents {
    public let configurationStore: any ConfigurationStoring
    public let credentialStore: any CredentialStoring
    public let permissionController: any PermissionControlling
    public let backendFactory: any TranslationBackendFactory
    /// Optional Homebrew Ollama lifecycle control. Tests and CLI paths use the
    /// no-op implementation so they never touch a real local service.
    public let ollamaLifecycle: any OllamaLifecycleControlling
    public let monitorFactory: MonitorFactory
    public let capturePipelineFactory: CaptureFactory
    public let statusItemFactory: StatusFactory
    public let overlayFactory: OverlayFactory
    public let selectedTextReaderFactory: SelectedTextReaderFactory
    public let selectionPopoverFactory: SelectionPopoverFactory
    public let selectionPointerMonitorFactory: SelectionPointerMonitorFactory
    public let regionSelectorFactory: RegionSelectorFactory
    public let regionCapturerFactory: RegionCapturerFactory
    public let regionOCRFactory: RegionOCRFactory
    public let hotkeyRegistrarFactory: HotkeyRegistrarFactory
    public let screenshotPopoverFactory: SelectionPopoverFactory
    public let screenshotTranslatedImagePresenterFactory: ScreenshotTranslatedImagePresenterFactory
    public let weChatChatPresenterFactory: WeChatChatPresenterFactory
    public let coordinatorFactory: CoordinatorFactory
    public let schedulerFactory: SchedulerFactory
    public let logger: any AppRuntimeLogger
    /// Optional in-page translation channel; nil keeps overlay bubbles only.
    public let inPageFactory: @MainActor () -> (any InPageTranslating)?

    public init(
        configurationStore: any ConfigurationStoring,
        credentialStore: any CredentialStoring,
        permissionController: any PermissionControlling,
        backendFactory: any TranslationBackendFactory,
        ollamaLifecycle: any OllamaLifecycleControlling = NoopOllamaLifecycle(),
        monitorFactory: @escaping MonitorFactory,
        capturePipelineFactory: @escaping CaptureFactory,
        statusItemFactory: @escaping StatusFactory,
        overlayFactory: @escaping OverlayFactory,
        selectedTextReaderFactory: @escaping SelectedTextReaderFactory = { NullSelectedTextReader() },
        selectionPopoverFactory: @escaping SelectionPopoverFactory = { NullSelectionPopover() },
        selectionPointerMonitorFactory: @escaping SelectionPointerMonitorFactory = { NullSelectionPointerMonitor() },
        regionSelectorFactory: @escaping RegionSelectorFactory = { NullRegionSelector() },
        regionCapturerFactory: @escaping RegionCapturerFactory = { NullRegionCapturer() },
        regionOCRFactory: @escaping RegionOCRFactory = { NullRegionOCR() },
        hotkeyRegistrarFactory: @escaping HotkeyRegistrarFactory = { NullHotkeyRegistrar() },
        screenshotPopoverFactory: @escaping SelectionPopoverFactory = { NullSelectionPopover() },
        screenshotTranslatedImagePresenterFactory: @escaping ScreenshotTranslatedImagePresenterFactory = { NullScreenshotTranslatedImagePresenter() },
        weChatChatPresenterFactory: @escaping WeChatChatPresenterFactory = { NullWeChatChatPresenter() },
        coordinatorFactory: @escaping CoordinatorFactory,
        schedulerFactory: @escaping SchedulerFactory,
        logger: any AppRuntimeLogger,
        inPageFactory: @escaping @MainActor () -> (any InPageTranslating)? = { nil }
    ) {
        self.configurationStore = configurationStore
        self.credentialStore = credentialStore
        self.permissionController = permissionController
        self.backendFactory = backendFactory
        self.ollamaLifecycle = ollamaLifecycle
        self.monitorFactory = monitorFactory
        self.capturePipelineFactory = capturePipelineFactory
        self.statusItemFactory = statusItemFactory
        self.overlayFactory = overlayFactory
        self.selectedTextReaderFactory = selectedTextReaderFactory
        self.selectionPopoverFactory = selectionPopoverFactory
        self.selectionPointerMonitorFactory = selectionPointerMonitorFactory
        self.regionSelectorFactory = regionSelectorFactory
        self.regionCapturerFactory = regionCapturerFactory
        self.regionOCRFactory = regionOCRFactory
        self.hotkeyRegistrarFactory = hotkeyRegistrarFactory
        self.screenshotPopoverFactory = screenshotPopoverFactory
        self.screenshotTranslatedImagePresenterFactory = screenshotTranslatedImagePresenterFactory
        self.weChatChatPresenterFactory = weChatChatPresenterFactory
        self.coordinatorFactory = coordinatorFactory
        self.schedulerFactory = schedulerFactory
        self.logger = logger
        self.inPageFactory = inPageFactory
    }

}
