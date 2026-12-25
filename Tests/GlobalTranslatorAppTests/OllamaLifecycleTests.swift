import CoreGraphics
import Foundation
import JavaScriptCore
import Testing
@testable import GlobalTranslatorApp
import GlobalTranslatorCapture
import GlobalTranslatorCore
import GlobalTranslatorEngine
import GlobalTranslatorRuntime

private actor FakeOllamaLifecycle: OllamaLifecycleControlling {
    private(set) var suspendCount = 0
    private(set) var resumeCount = 0
    var suspendOutcome: OllamaLifecycleOutcome = .stopped
    var resumeOutcome: OllamaLifecycleOutcome = .started
    var suspendDelay: Duration?

    func setSuspendDelay(_ delay: Duration?) { suspendDelay = delay }

    func suspend() async -> OllamaLifecycleOutcome {
        suspendCount += 1
        if let suspendDelay { try? await Task.sleep(for: suspendDelay) }
        return suspendOutcome
    }

    func resume(baseURL: URL) async -> OllamaLifecycleOutcome {
        resumeCount += 1
        return resumeOutcome
    }
}

private actor FakeBrewRunner: OllamaCommandRunning {
    private(set) var running = true
    private(set) var installed = true
    private(set) var registered = false
    private(set) var commands: [[String]] = []

    func setRunning(_ value: Bool) { running = value }
    func setInstalled(_ value: Bool) { installed = value }
    func setRegistered(_ value: Bool) { registered = value }

    func run(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> OllamaCommandResult {
        commands.append(arguments)
        switch arguments {
        case ["services", "info", "ollama", "--json"]:
            let services: [[String: Any]] = installed
                ? [[
                    "name": "ollama",
                    "running": running,
                    "loaded": running,
                    "registered": registered,
                    "schedulable": registered,
                    "pid": running ? 75_627 : 0
                ]]
                : []
            let data = try JSONSerialization.data(withJSONObject: services)
            return OllamaCommandResult(
                exitCode: 0,
                output: String(decoding: data, as: UTF8.self)
            )
        case ["services", "stop", "--keep", "ollama"]:
            running = false
            return OllamaCommandResult(exitCode: 0, output: "stopped")
        case ["services", "run", "ollama"]:
            running = true
            return OllamaCommandResult(exitCode: 0, output: "started")
        case ["services", "start", "ollama"]:
            running = true
            registered = true
            return OllamaCommandResult(exitCode: 0, output: "started")
        default:
            return OllamaCommandResult(exitCode: 1, output: "")
        }
    }
}

struct HomebrewOllamaLifecycleTests {
    @Test
    func suspendAndResumeUseOnlyHomebrewServiceCommands() async {
        let runner = FakeBrewRunner()
        let lifecycle = HomebrewOllamaLifecycle(
            brewURL: URL(fileURLWithPath: "/tmp/fake-brew"),
            runner: runner,
            commandTimeout: 1,
            waitTimeout: 1,
            statusPollInterval: .milliseconds(1),
            readinessProbe: { _ in true }
        )
        #expect(await lifecycle.suspend() == .stopped)
        #expect(await runner.running == false)
        #expect(await lifecycle.suspend() == .alreadyStopped)
        #expect(await lifecycle.resume(baseURL: URL(string: "http://127.0.0.1:11434/v1")!) == .started)
        #expect(await runner.running == true)
        #expect(await lifecycle.resume(baseURL: URL(string: "http://127.0.0.1:11434/v1")!) == .alreadyRunning)
        let commands = await runner.commands
        #expect(commands.contains(["services", "stop", "--keep", "ollama"]))
        // An initially unregistered service is restarted with `run` so the app
        // does not add an Ollama login item behind the user's back.
        #expect(commands.contains(["services", "run", "ollama"]))
        #expect(!commands.contains(["services", "start", "ollama"]))
    }

    @Test
    func previouslyRegisteredServiceIsRestartedWithStart() async {
        let runner = FakeBrewRunner()
        await runner.setRegistered(true)
        let lifecycle = HomebrewOllamaLifecycle(
            brewURL: URL(fileURLWithPath: "/tmp/fake-brew"),
            runner: runner,
            commandTimeout: 1,
            waitTimeout: 1,
            statusPollInterval: .milliseconds(1),
            readinessProbe: { _ in true }
        )
        #expect(await lifecycle.suspend() == .stopped)
        #expect(await lifecycle.resume(baseURL: URL(string: "http://127.0.0.1:11434/v1")!) == .started)
        let commands = await runner.commands
        #expect(commands.contains(["services", "stop", "--keep", "ollama"]))
        #expect(commands.contains(["services", "start", "ollama"]))
        #expect(!commands.contains(["services", "run", "ollama"]))
    }

    @Test
    func readinessURLPointsAtOllamaNativeAPI() {
        #expect(
            HomebrewOllamaLifecycle.readinessURL(
                for: URL(string: "http://127.0.0.1:11434/v1")!
            )?.absoluteString == "http://127.0.0.1:11434/api/tags"
        )
        #expect(
            HomebrewOllamaLifecycle.readinessURL(
                for: URL(string: "http://localhost:11434/v1/")!
            )?.absoluteString == "http://localhost:11434/api/tags"
        )
    }

    @Test
    func resumeFailsIfHTTPNeverBecomesReady() async {
        let runner = FakeBrewRunner()
        await runner.setRunning(false)
        await runner.setRegistered(true)
        let lifecycle = HomebrewOllamaLifecycle(
            brewURL: URL(fileURLWithPath: "/tmp/fake-brew"),
            runner: runner,
            commandTimeout: 1,
            waitTimeout: 0.1,
            statusPollInterval: .milliseconds(1),
            readinessProbe: { _ in false }
        )
        #expect(await lifecycle.resume(baseURL: URL(string: "http://127.0.0.1:11434/v1")!) == .failed("start_http_not_ready"))
    }

    @Test
    func registrationSurvivesANewLifecycleInstanceAfterAppRestart() async {
        let runner = FakeBrewRunner()
        await runner.setRegistered(true)
        let first = HomebrewOllamaLifecycle(
            brewURL: URL(fileURLWithPath: "/tmp/fake-brew"),
            runner: runner,
            commandTimeout: 1,
            waitTimeout: 1,
            statusPollInterval: .milliseconds(1),
            readinessProbe: { _ in true }
        )
        #expect(await first.suspend() == .stopped)

        // Simulate an app restart while the backend is still cloud: the
        // registration decision comes from `brew services info`, not memory.
        let second = HomebrewOllamaLifecycle(
            brewURL: URL(fileURLWithPath: "/tmp/fake-brew"),
            runner: runner,
            commandTimeout: 1,
            waitTimeout: 1,
            statusPollInterval: .milliseconds(1),
            readinessProbe: { _ in true }
        )
        #expect(await second.resume(baseURL: URL(string: "http://127.0.0.1:11434/v1")!) == .started)
        let commands = await runner.commands
        #expect(commands.contains(["services", "start", "ollama"]))
        #expect(!commands.contains(["services", "run", "ollama"]))
    }

    @Test
    func missingHomebrewServiceIsUnsupportedAndNotTouched() async {
        let runner = FakeBrewRunner()
        await runner.setInstalled(false)
        let lifecycle = HomebrewOllamaLifecycle(
            brewURL: URL(fileURLWithPath: "/tmp/fake-brew"),
            runner: runner,
            commandTimeout: 1,
            waitTimeout: 1,
            statusPollInterval: .milliseconds(1),
            readinessProbe: { _ in true }
        )
        #expect(await lifecycle.suspend() == .unsupported("brew_service_unavailable"))
        #expect(await lifecycle.resume(baseURL: URL(string: "http://127.0.0.1:11434/v1")!) == .unsupported("brew_service_unavailable"))
        let commands = await runner.commands
        #expect(!commands.contains(["services", "stop", "--keep", "ollama"]))
        #expect(!commands.contains(["services", "start", "ollama"]))
    }

    @Test
    func noBrewExecutableNeverRunsACommand() async {
        let runner = FakeBrewRunner()
        let lifecycle = HomebrewOllamaLifecycle(
            brewURL: nil,
            runner: runner,
            commandTimeout: 1,
            waitTimeout: 1,
            statusPollInterval: .milliseconds(1),
            readinessProbe: { _ in true }
        )
        #expect(await lifecycle.suspend() == .unsupported("brew_service_unavailable"))
        #expect(await lifecycle.resume(baseURL: URL(string: "http://127.0.0.1:11434/v1")!) == .unsupported("brew_service_unavailable"))
        #expect(await runner.commands.isEmpty)
    }

    @Test
    func systemRunnerExecutesAbsoluteExecutableWithoutAShell() async throws {
        let result = try await SystemOllamaCommandRunner().run(
            executable: URL(fileURLWithPath: "/bin/echo"),
            arguments: ["ollama-lifecycle-probe"],
            timeout: 2
        )
        #expect(result.exitCode == 0)
        #expect(result.output.contains("ollama-lifecycle-probe"))
    }

    @Test
    func systemRunnerDrainsLargeOutputWithoutPipeDeadlock() async throws {
        // Output >128KB exceeds typical 64KB Darwin pipe capacity and would deadlock
        // if the runner waited for termination before draining the pipe.
        let result = try await SystemOllamaCommandRunner().run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "python3 - <<'EOF'\nprint('x' * 200000)\nEOF"],
            timeout: 5
        )
        #expect(result.exitCode == 0)
        #expect(result.output.utf8.count >= 200_000)
    }

    @Test
    func systemRunnerCapsOutputAt256KiBCancelsAndSanitizesEnvironment() async throws {
        let oversized = try await SystemOllamaCommandRunner().run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "python3 - <<'EOF'\nprint('x' * 400000)\nEOF"],
            timeout: 5
        )
        #expect(oversized.exitCode == 0)
        #expect(oversized.output.utf8.count <= SystemOllamaCommandRunner.maximumOutputBytes)

        let sanitized = SystemOllamaCommandRunner.sanitizedEnvironment(source: [
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/test",
            "USER": "test",
            "TMPDIR": "/tmp",
            "LANG": "en_US.UTF-8",
            "DEEPSEEK_API_KEY": "sk-secret-must-not-leak",
            "DYLD_INSERT_LIBRARIES": "/evil.dylib"
        ])
        #expect(sanitized["DEEPSEEK_API_KEY"] == nil)
        #expect(sanitized["DYLD_INSERT_LIBRARIES"] == nil)
        #expect(sanitized["HOMEBREW_NO_AUTO_UPDATE"] == "1")
        #expect(sanitized["HOME"] == "/Users/test")

        let task = Task {
            try await SystemOllamaCommandRunner().run(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["10"],
                timeout: 10
            )
        }
        try? await Task.sleep(for: .milliseconds(60))
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test
    func discoverBrewRejectsSymlinkAndWorldWritableBinaries() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-brew-trust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let realBrew = dir.appendingPathComponent("brew")
        try Data("#!/bin/sh\n".utf8).write(to: realBrew)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: realBrew.path)
        #expect(HomebrewOllamaLifecycle.discoverBrew(candidates: [realBrew.path])?.path == realBrew.path)

        let symlinkBrew = dir.appendingPathComponent("brew-link")
        try FileManager.default.createSymbolicLink(at: symlinkBrew, withDestinationURL: realBrew)
        #expect(HomebrewOllamaLifecycle.discoverBrew(candidates: [symlinkBrew.path]) == nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: realBrew.path)
        #expect(HomebrewOllamaLifecycle.discoverBrew(candidates: [realBrew.path]) == nil)
    }
}

struct CDPAndSessionHardeningTests {
    @Test
    func cdpReplacementScriptsPreserveDollarTokensVerbatim() throws {
        let replacement = "价格 $100 原文 $& 双符号 $$ 后缀 $'"
        let expression = try CDPInPageTranslator.applyExpression(for: ["0": replacement])
        #expect(expression.contains("() => m[id]"))
        #expect(CDPInPageTranslator.extractScript.contains("() => entry.translation"))

        let context = try #require(JSContext())
        context.evaluateScript("""
        var window = {};
        var textNode = { isConnected: true, nodeValue: "  Price here  " };
        window.__gtTranslator = {
            nodes: { "0": textNode },
            requested: { "0": "Price here" },
            entries: {}
        };
        """)
        _ = context.evaluateScript(expression)
        let applied = context.evaluateScript("textNode.nodeValue")?.toString()
        #expect(applied == "  " + replacement + "  ")
    }

    @Test
    func cdpWebSocketClientDispatchesOutOfOrderConcurrentResponsesByRequestID() async throws {
        let transport = OutOfOrderCDPTransport()
        let client = CDPWebSocketClient(transport: transport)
        let emptyParams = Data("{}".utf8)
        async let firstData = client.sendRawRPC(method: "Method.one", paramsData: emptyParams, timeoutSeconds: 3)
        async let secondData = client.sendRawRPC(method: "Method.two", paramsData: emptyParams, timeoutSeconds: 3)
        let (d1, d2) = try await (firstData, secondData)
        let r1 = try #require(try JSONSerialization.jsonObject(with: d1) as? [String: Any])
        let r2 = try #require(try JSONSerialization.jsonObject(with: d2) as? [String: Any])
        #expect(r1["echo"] as? String == "Method.one")
        #expect(r2["echo"] as? String == "Method.two")
        await client.close()
    }

    @Test
    func liveBridgeBackendIsNonPreemptingSerialBackend() throws {
        let factory = LiveTranslationBackendFactory()
        let config = AppConfiguration(backend: .local, localModel: "qwen")
        let bridge = try factory.makeBridgeBackend(
            kind: .local,
            configuration: config,
            credentials: RecordingCredentialStore(value: nil)
        )
        #expect(bridge is SerializingTranslationBackend)
    }

    @Test
    @MainActor
    func streamingSelectionEchoSkipsDuplicatePlainSelectionFallback() async throws {
        let backend = EchoingSelectionBackend()
        let coordinator = TranslationCoordinator(
            backends: [backend],
            permissions: FakePermissionController(snapshot: .allGranted)
        )
        let session = TranslationSession(
            monitor: FakeWindowMonitor(),
            capture: StubCapturePipeline(),
            overlay: FakeOverlay(),
            permissions: FakePermissionController(snapshot: .allGranted),
            coordinatorFactory: { _, _ in coordinator },
            schedulerFactory: { _, _, _ in NoopTranslationScheduler() },
            logger: NullAppRuntimeLogger(),
            statusHandler: { _ in }
        )
        session.configure(
            backends: [backend],
            backend: .local,
            model: "qwen",
            visionFallbackEnabled: false
        )
        await #expect(throws: SelectionTranslateError.emptyResult) {
            _ = try await session.translateSelectionStreaming("Please review the pull request") { _ in }
        }
        // 1 streaming call + 1 structured retry, and ZERO duplicate completePlain fallback calls.
        #expect(await backend.streamCalls == 1)
        #expect(await backend.translateCalls == 1)
        #expect(await backend.completePlainCalls == 0)
    }

    @Test
    @MainActor
    func inPageFailureLogsFixedErrorCodeWithoutRawExceptionText() async throws {
        let logger = RecordingLogger()
        let failingInPage = FailingRawJSInPageTranslator()
        let session = TranslationSession(
            monitor: FakeWindowMonitor(),
            capture: StubCapturePipeline(),
            overlay: FakeOverlay(),
            permissions: FakePermissionController(snapshot: .allGranted),
            coordinatorFactory: { backends, sink in TranslationCoordinator(backends: backends, eventSink: sink) },
            schedulerFactory: { _, _, _ in NoopTranslationScheduler() },
            logger: logger,
            statusHandler: { _ in },
            inPage: failingInPage,
            translatedBundleIdentifiers: ["com.google.Chrome"]
        )
        session.configure(
            backends: [StubBackend(kind: .local)],
            backend: .local,
            model: "qwen",
            visionFallbackEnabled: false
        )
        session.start()
        session.handleWindow(ActiveWindowDescriptor(
            pid: 42,
            bundleIdentifier: "com.google.Chrome",
            windowID: 1,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 1
        ))
        let deadline = ContinuousClock.now + .seconds(2)
        while !logger.records.contains(where: { $0.0 == "inpage_failed" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let record = try #require(logger.records.first(where: { $0.0 == "inpage_failed" }))
        #expect(record.1["reason"] == CDPErrorCode.scriptException.rawValue)
        #expect(record.1["reason"]?.contains("SECRET_PAGE_CONTENT") != true)
        session.stop()
    }
}

private struct StubCapturePipeline: CapturePipelining {
    func capture(_ descriptor: ActiveWindowDescriptor) async throws -> CaptureSnapshot {
        CaptureSnapshot(window: CapturedWindow(descriptor: descriptor, regions: [], source: .accessibility))
    }
}

private actor OutOfOrderCDPTransport: CDPWebSocketTransport {
    private var queue: [Data] = []
    private var waiters: [CheckedContinuation<Data, any Error>] = []
    private var closed = false
    private var buffered: [(id: Int, method: String)] = []

    func sendText(_ text: String) async throws {
        guard !closed,
              let data = text.data(using: .utf8),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["id"] as? Int,
              let method = json["method"] as? String else {
            return
        }
        buffered.append((id: id, method: method))
        // Once two requests are in flight, deliver responses in REVERSE order
        // plus an unrelated Runtime event in between.
        if buffered.count == 2 {
            enqueue(Data(#"{"method":"Runtime.consoleAPICalled","params":{}}"#.utf8))
            for item in buffered.reversed() {
                let response = try JSONSerialization.data(withJSONObject: [
                    "id": item.id,
                    "result": ["echo": item.method]
                ])
                enqueue(response)
            }
            buffered.removeAll()
        }
    }

    func receiveMessage() async throws -> Data {
        if !queue.isEmpty {
            return queue.removeFirst()
        }
        if closed {
            throw CancellationError()
        }
        return try await withCheckedThrowingContinuation { continuation in
            if !queue.isEmpty {
                continuation.resume(returning: queue.removeFirst())
            } else if closed {
                continuation.resume(throwing: CancellationError())
            } else {
                waiters.append(continuation)
            }
        }
    }

    nonisolated func close() {
        Task { await self.finish() }
    }

    private func enqueue(_ payload: Data) {
        if !waiters.isEmpty {
            waiters.removeFirst().resume(returning: payload)
        } else {
            queue.append(payload)
        }
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume(throwing: CancellationError())
        }
    }
}

private actor EchoingSelectionBackend: TranslationBackend {
    let kind: BackendKind = .local
    private(set) var streamCalls = 0
    private(set) var translateCalls = 0
    private(set) var completePlainCalls = 0

    func healthCheck() async -> BackendHealth {
        BackendHealth(status: .healthy, message: "ok")
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        translateCalls += 1
        throw TranslationError.invalidResponse("translation copied the source")
    }

    func completePlain(system _: String, user: String) async throws -> String {
        completePlainCalls += 1
        return user
    }

    func streamPlain(
        system _: String,
        user: String,
        onDelta _: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        streamCalls += 1
        return user
    }
}

private final class FailingRawJSInPageTranslator: InPageTranslating, @unchecked Sendable {
    func isApplicable(bundleIdentifier _: String, windowPID _: Int32) async -> Bool { true }
    func extract(windowRevision _: UInt64) async throws -> [InPageText] {
        throw CDPError.failed(.scriptException)
    }
    func apply(_ replacements: [InPageReplacement]) async throws {}
}

@MainActor
extension ApplicationControllerTests {
    @Test
    func switchingToCloudStopsOllamaAndSwitchingBackStartsIt() async throws {
        let lifecycle = FakeOllamaLifecycle()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: false,
            backend: .local,
            localModel: "test"
        ))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, ollamaLifecycle: lifecycle)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        #expect(await lifecycle.suspendCount == 0)
        #expect(await lifecycle.resumeCount == 0)

        controller.selectBackend(.deepSeekCloud)
        try await waitForLifecycle { await lifecycle.suspendCount == 1 }
        #expect(await lifecycle.resumeCount == 0)
        #expect(controller.configuration.backend == .deepSeekCloud)

        controller.selectBackend(.local)
        try await waitForLifecycle { await lifecycle.resumeCount == 1 }
        #expect(await lifecycle.suspendCount == 1)
        #expect(controller.configuration.backend == .local)
        await controller.stop()
    }

    @Test
    func rapidCloudThenLocalLeavesOllamaRunning() async throws {
        let lifecycle = FakeOllamaLifecycle()
        await lifecycle.setSuspendDelay(.milliseconds(80))
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: false,
            backend: .local,
            localModel: "test"
        ))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, ollamaLifecycle: lifecycle)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)

        controller.selectBackend(.deepSeekCloud)
        try await waitForLifecycle { await lifecycle.suspendCount == 1 }
        controller.selectBackend(.local)
        try await waitForLifecycle { await lifecycle.resumeCount == 1 }
        #expect(await lifecycle.suspendCount == 1)
        #expect(controller.configuration.backend == .local)
        await controller.stop()
    }

    @Test
    func customLocalEndpointNeverStopsHomebrewOllama() async throws {
        let lifecycle = FakeOllamaLifecycle()
        let store = RecordingConfigurationStore(configuration: AppConfiguration(
            autoTranslateEnabled: false,
            backend: .local,
            localBaseURL: URL(string: "http://127.0.0.1:12345/v1")!,
            localModel: "test"
        ))
        let controller = ApplicationController(
            paths: try RuntimePaths(validatingRoot: temporaryRoot()),
            components: makeComponents(store: store, ollamaLifecycle: lifecycle)
        )
        try await controller.start()
        await waitForStartupHealthCheck(controller)
        controller.selectBackend(.deepSeekCloud)
        try await waitForLifecycle { controller.ollamaLifecycleTask == nil }
        #expect(await lifecycle.suspendCount == 0)
        await controller.stop()
    }

    @Test
    func defaultOllamaEndpointIsManaged() {
        #expect(ApplicationController.shouldManageOllama(for: AppConfiguration()))
        #expect(ApplicationController.shouldManageOllama(for: AppConfiguration(
            localBaseURL: URL(string: "http://localhost:11434/v1")!
        )))
        #expect(!ApplicationController.shouldManageOllama(for: AppConfiguration(
            localBaseURL: URL(string: "http://127.0.0.1:12345/v1")!
        )))
        #expect(!ApplicationController.shouldManageOllama(for: AppConfiguration(
            localBaseURL: URL(string: "http://192.168.1.20:11434/v1")!
        )))
        #expect(!ApplicationController.shouldManageOllama(for: AppConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1:11434/v1")!
        )))
    }

    private func waitForLifecycle(
        timeout: TimeInterval = 5,
        _ condition: @escaping () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !(await condition()), ContinuousClock.now < deadline {
            await Task.yield()
            if await condition() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await condition())
    }
}
