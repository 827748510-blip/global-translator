import Foundation
import Testing
@testable import GlobalTranslatorCore

struct BackendHardeningTests {
    // MARK: - SSE Stream Completion & In-Stream Error Validation

    @Test
    func deepSeekStreamRejectsAbruptDropWithoutCompletedEvent() async throws {
        let chunks: [Data] = [
            Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"你好\"}\n".utf8),
            Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"半截\"}\n".utf8)
        ]
        let transport = HardeningStreamTransport(statusCode: 200, chunks: chunks)
        let backend = DeepSeekBackend(
            transport: transport,
            credentialStore: HardeningCredentials(value: "sk-test"),
            retryPolicy: .disabled
        )
        do {
            _ = try await backend.streamPlain(system: "Translate", user: "Hello") { _ in }
            Issue.record("expected invalidResponse for abrupt SSE drop")
        } catch let error as TranslationError {
            guard case .invalidResponse(let message) = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
            #expect(message.contains("completion"))
        }
    }

    @Test
    func deepSeekStreamRejectsIncompleteAndFailedEvents() async throws {
        for eventType in ["response.incomplete", "response.failed", "error"] {
            let chunks: [Data] = [
                Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"部分\"}\n".utf8),
                Data("data: {\"type\":\"\(eventType)\"}\n".utf8)
            ]
            let backend = DeepSeekBackend(
                transport: HardeningStreamTransport(statusCode: 200, chunks: chunks),
                credentialStore: HardeningCredentials(value: "sk-test"),
                retryPolicy: .disabled
            )
            do {
                _ = try await backend.streamPlain(system: "Translate", user: "Hello") { _ in }
                Issue.record("expected invalidResponse for \(eventType)")
            } catch let error as TranslationError {
                guard case .invalidResponse = error else {
                    Issue.record("unexpected error: \(error)")
                    return
                }
            }
        }
    }

    @Test
    func localStreamRejectsAbruptDropInStreamErrorAndLengthTruncation() async throws {
        // 1. Abrupt drop without [DONE] or finish_reason == "stop".
        let dropBackend = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b",
            transport: HardeningStreamTransport(statusCode: 200, chunks: [
                Data("data: {\"choices\":[{\"delta\":{\"content\":\"半截\"}}]}\n".utf8)
            ]),
            retryPolicy: .disabled
        )
        await expectInvalidResponse {
            _ = try await dropBackend.streamPlain(system: "Translate", user: "Hello") { _ in }
        }

        // 2. In-stream error object.
        let errorBackend = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b",
            transport: HardeningStreamTransport(statusCode: 200, chunks: [
                Data("data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n".utf8),
                Data("data: {\"error\":{\"message\":\"context overflow\"}}\n".utf8),
                Data("data: [DONE]\n\n".utf8)
            ]),
            retryPolicy: .disabled
        )
        await expectInvalidResponse {
            _ = try await errorBackend.streamPlain(system: "Translate", user: "Hello") { _ in }
        }

        // 3. Truncated due to finish_reason == "length" even with [DONE].
        let truncatedBackend = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b",
            transport: HardeningStreamTransport(statusCode: 200, chunks: [
                Data("data: {\"choices\":[{\"delta\":{\"content\":\"截断\"},\"finish_reason\":\"length\"}]}\n".utf8),
                Data("data: [DONE]\n\n".utf8)
            ]),
            retryPolicy: .disabled
        )
        await expectInvalidResponse {
            _ = try await truncatedBackend.streamPlain(system: "Translate", user: "Hello") { _ in }
        }

        // 4. Explicit finish_reason == "stop" succeeds cleanly.
        let stopBackend = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b",
            transport: HardeningStreamTransport(statusCode: 200, chunks: [
                Data("data: {\"choices\":[{\"delta\":{\"content\":\"完整\"},\"finish_reason\":\"stop\"}]}\n".utf8)
            ]),
            retryPolicy: .disabled
        )
        let text = try await stopBackend.streamPlain(system: "Translate", user: "Hello") { _ in }
        #expect(text == "完整")
    }

    // MARK: - Bounded Exponential Backoff Retry

    @Test
    func deepSeekRetriesTransient503And429WithBoundedAttempts() async throws {
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let okBody = Data(#"{"output":[{"type":"message","content":[{"type":"output_text","text":"{\"translations\":[{\"segmentId\":\"00000000-0000-0000-0000-000000000001\",\"text\":\"你好\"}]}"}]}]}"#.utf8)
        let transport = ScriptedTransport(steps: [
            .response(HTTPResponse(statusCode: 503, headers: [:], body: Data())),
            .response(HTTPResponse(statusCode: 429, headers: [:], body: Data())),
            .response(HTTPResponse(statusCode: 200, headers: [:], body: okBody))
        ])
        let sleepRecorder = SleepRecorder()
        let policy = AdapterRetryPolicy(
            maxRetries: 2,
            baseDelay: 0.25,
            maxDelay: 2.0,
            maxRetryAfterToWait: 2.0,
            jitterFactor: { 1.0 },
            sleep: { seconds in await sleepRecorder.record(seconds) }
        )
        let backend = DeepSeekBackend(
            transport: transport,
            credentialStore: HardeningCredentials(value: "sk-test"),
            retryPolicy: policy
        )
        let result = try await backend.translate(
            TranslationRequest(windowRevision: 1, items: [TranslationItem(id: id, sourceText: "hello")])
        )
        #expect(result.translations.first?.simplifiedChineseText == "你好")
        #expect(await transport.callCount == 3)
        #expect(await sleepRecorder.delays == [0.25, 0.5])
    }

    @Test
    func localRetriesTimeoutAnd502ThenStopsAtMaxRetries() async throws {
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let okBody = Data(#"{"choices":[{"message":{"content":"{\"0\":\"你好\"}"}}]}"#.utf8)
        let transport = ScriptedTransport(steps: [
            .error(HTTPTransportError.timeout),
            .response(HTTPResponse(statusCode: 502, headers: [:], body: Data())),
            .response(HTTPResponse(statusCode: 200, headers: [:], body: okBody))
        ])
        let policy = AdapterRetryPolicy(
            maxRetries: 2,
            baseDelay: 0.1,
            maxDelay: 1.0,
            jitterFactor: { 1.0 },
            sleep: { _ in }
        )
        let backend = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen",
            transport: transport,
            retryPolicy: policy
        )
        let result = try await backend.translate(
            TranslationRequest(windowRevision: 1, items: [TranslationItem(id: id, sourceText: "hello")])
        )
        #expect(result.translations.first?.simplifiedChineseText == "你好")
        #expect(await transport.callCount == 3)

        // Exhausting retries surfaces the underlying server error without looping.
        let alwaysFail = ScriptedTransport(steps: [
            .response(HTTPResponse(statusCode: 504, headers: [:], body: Data())),
            .response(HTTPResponse(statusCode: 504, headers: [:], body: Data())),
            .response(HTTPResponse(statusCode: 504, headers: [:], body: Data())),
            .response(HTTPResponse(statusCode: 200, headers: [:], body: okBody))
        ])
        let failingBackend = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen",
            transport: alwaysFail,
            retryPolicy: policy
        )
        await #expect(throws: TranslationError.serverFailure(statusCode: 504)) {
            _ = try await failingBackend.translate(
                TranslationRequest(windowRevision: 1, items: [TranslationItem(id: id, sourceText: "hello")])
            )
        }
        #expect(await alwaysFail.callCount == 3)
    }

    // MARK: - Error Mapping & Cancellation Propagation

    @Test
    func backendsPropagateCancellationErrorInsteadOfNetworkFailure() async throws {
        let id = UUID()
        let request = TranslationRequest(windowRevision: 1, items: [TranslationItem(id: id, sourceText: "hello")])
        let deepSeek = DeepSeekBackend(
            transport: ScriptedTransport(steps: [.error(CancellationError())]),
            credentialStore: HardeningCredentials(value: "sk-test"),
            retryPolicy: .disabled
        )
        await #expect(throws: CancellationError.self) {
            _ = try await deepSeek.translate(request)
        }

        let local = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen",
            transport: ScriptedTransport(steps: [.error(CancellationError()), .error(CancellationError())]),
            retryPolicy: .disabled
        )
        await #expect(throws: CancellationError.self) {
            _ = try await local.translate(request)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await local.streamPlain(system: "s", user: "u") { _ in }
        }
    }

    @Test
    func keychainReadFailureMapsToMissingCredentialNotNetworkFailure() async throws {
        let id = UUID()
        let request = TranslationRequest(windowRevision: 1, items: [TranslationItem(id: id, sourceText: "hello")])
        let backend = DeepSeekBackend(
            transport: ScriptedTransport(steps: []),
            credentialStore: ThrowingCredentials(),
            retryPolicy: .disabled
        )
        await #expect(throws: TranslationError.missingCredential) {
            _ = try await backend.translate(request)
        }
        await #expect(throws: TranslationError.missingCredential) {
            _ = try await backend.completePlain(system: "sys", user: "user")
        }
        await #expect(throws: TranslationError.missingCredential) {
            _ = try await backend.streamPlain(system: "sys", user: "user") { _ in }
        }
    }

    @Test
    func adapterHTTPMappingDistinguishesInvalidResponseResponseTooLargeAnd404() {
        #expect(AdapterHTTPMapping.error(for: HTTPTransportError.responseTooLarge) == .invalidResponse("response body is too large"))
        #expect(AdapterHTTPMapping.error(for: HTTPTransportError.invalidResponse) == .invalidResponse("invalid HTTP response"))
        #expect(
            AdapterHTTPMapping.error(for: HTTPResponse(statusCode: 404, headers: [:], body: Data()))
                == .modelUnavailable
        )
    }

    // MARK: - Coalescing Cancellation Propagation & Non-Preempting Mode

    @Test
    func coalescingCancelsWaiterImmediatelyAndCancelsUnderlyingOnlyWhenLastWaiterCancels() async throws {
        let base = SlowCancellableBackend(delay: .seconds(5))
        let coalescer = CoalescingTranslationBackend(
            base: base,
            preemptsDifferentKeys: true,
            orphanCancellationGrace: .zero
        )
        let req1 = TranslationRequest(windowRevision: 1, items: [TranslationItem(id: UUID(), sourceText: "slow")])
        let req2 = TranslationRequest(windowRevision: 2, items: [TranslationItem(id: UUID(), sourceText: "slow")])

        let waiter1 = Task { try await coalescer.translate(req1) }
        for _ in 0..<200 where await base.startedCount == 0 { await Task.yield() }
        let waiter2 = Task { try await coalescer.translate(req2) }
        await Task.yield()

        // Cancel waiter1 -> wakes up immediately; waiter2 keeps flight alive.
        let cancelStart = ContinuousClock.now
        waiter1.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await waiter1.value
        }
        #expect(ContinuousClock.now - cancelStart < .milliseconds(500))
        #expect(await base.cancelledCount == 0)

        // Cancel waiter2 (last waiter) -> wakes immediately AND cancels underlying flight.
        waiter2.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await waiter2.value
        }
        for _ in 0..<200 where await base.cancelledCount == 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await base.cancelledCount == 1)
    }

    @Test
    func nonPreemptingCoalescerDoesNotCancelOtherKeysInFlight() async throws {
        let base = SlowCancellableBackend(delay: .milliseconds(60))
        let coalescer = CoalescingTranslationBackend(
            base: base,
            preemptsDifferentKeys: false,
            orphanCancellationGrace: .zero
        )
        let first = TranslationRequest(windowRevision: 1, items: [TranslationItem(id: UUID(), sourceText: "tab A")])
        let second = TranslationRequest(windowRevision: 2, items: [TranslationItem(id: UUID(), sourceText: "tab B")])
        async let r1 = coalescer.translate(first)
        async let r2 = coalescer.translate(second)
        let (out1, out2) = try await (r1, r2)
        #expect(out1.translations.first?.simplifiedChineseText == "译:tab A")
        #expect(out2.translations.first?.simplifiedChineseText == "译:tab B")
        #expect(await base.cancelledCount == 0)
    }

    // MARK: - TranslationCache Key Release

    @Test
    func translationCacheReleasesKeyReferencesInFreedSlots() async {
        let cache = TranslationCache(capacity: 2)
        let keyA = TranslationCacheKey(source: "alpha", backend: .local, model: "m", targetLanguage: "zh-Hans")
        let keyB = TranslationCacheKey(source: "beta", backend: .local, model: "m", targetLanguage: "zh-Hans")
        let keyC = TranslationCacheKey(source: "gamma", backend: .local, model: "m", targetLanguage: "zh-Hans")
        await cache.insert("甲", for: keyA)
        await cache.insert("乙", for: keyB)
        await cache.removeValue(for: keyA)
        #expect(await cache.retainedFreeSlotKeyCount == 0)
        await cache.insert("丙", for: keyC)
        await cache.insert("丁", for: keyA)
        #expect(await cache.retainedFreeSlotKeyCount == 0)
    }

    // MARK: - EndpointValidator Reserved Port & Loopback Proxy Bypass

    @Test
    func endpointValidatorRejectsAppBridgePort9233() {
        for raw in [
            "http://127.0.0.1:9233/v1",
            "http://localhost:9233/v1",
            "http://[::1]:9233/v1"
        ] {
            #expect(throws: EndpointValidationError.reservedPort) {
                _ = try EndpointValidator.validateLocalBaseURL(URL(string: raw)!)
            }
        }
        #expect(URLSessionHTTPTransport.isLoopbackURL(URL(string: "http://127.0.0.1:11434/v1")))
        #expect(URLSessionHTTPTransport.isLoopbackURL(URL(string: "http://localhost:11434/v1")))
        #expect(URLSessionHTTPTransport.isLoopbackURL(URL(string: "http://[::1]:11434/v1")))
        #expect(!URLSessionHTTPTransport.isLoopbackURL(URL(string: "https://api.deepseek.com/responses")))

        let transport = URLSessionHTTPTransport()
        #expect(transport.loopbackProxyDictionary?.isEmpty == true)
        let loopbackConfig = LoopbackURLSessionFactory.makeConfiguration()
        #expect(loopbackConfig.connectionProxyDictionary?.isEmpty == true)
    }

    // MARK: - Local Lightweight Health Probe Bypasses Serial Lock

    @Test
    func localLightweightHealthProbeOnlyChecksModelsAndBypassesSerialLock() async throws {
        let modelsBody = Data(#"{"data":[{"id":"qwen-local"}]}"#.utf8)
        let transport = ScriptedTransport(steps: [
            .response(HTTPResponse(statusCode: 200, headers: [:], body: modelsBody))
        ])
        let local = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen-local",
            transport: transport,
            retryPolicy: .disabled
        )
        let health = await local.lightweightHealthCheck()
        #expect(health.status == .healthy)
        #expect(health.availableModels == ["qwen-local"])
        #expect(await transport.callCount == 1)
        #expect(await transport.paths == ["/v1/models"])

        // Verify SerializingTranslationBackend.lightweightHealthCheck does not block behind an active generation.
        let slow = SlowCancellableBackend(delay: .seconds(5))
        let serial = SerializingTranslationBackend(base: slow)
        let busyTask = Task {
            try? await serial.translate(TranslationRequest(
                windowRevision: 1,
                items: [TranslationItem(id: UUID(), sourceText: "busy")]
            ))
        }
        for _ in 0..<200 where await slow.startedCount == 0 { await Task.yield() }
        let start = ContinuousClock.now
        let serialLight = await serial.lightweightHealthCheck()
        #expect(serialLight.status == .healthy)
        #expect(ContinuousClock.now - start < .milliseconds(500))
        busyTask.cancel()
        _ = await busyTask.value
    }

    // MARK: - WhisperCppLocator Ancestor Directory Validation

    @Test
    func whisperLocatorRejectsWorldWritableAndGroupWritableAncestorDirectories() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-whisper-ancestors-\(UUID().uuidString)", isDirectory: true)
        let unsafeParent = root.appendingPathComponent("unsafe-parent", isDirectory: true)
        let safeChild = unsafeParent.appendingPathComponent("safe-child", isDirectory: true)
        try FileManager.default.createDirectory(at: safeChild, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unsafeParent.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: safeChild.path)

        let binary = safeChild.appendingPathComponent("whisper-cli")
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        #expect(WhisperCppLocator.isTrustedLocalFile(binary, requireExecutable: true))

        // World-writable ancestor must fail even if immediate parent is 0700.
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: unsafeParent.path)
        #expect(!WhisperCppLocator.isTrustedLocalFile(binary, requireExecutable: true))

        // Group-writable ancestor outside Homebrew prefixes must also fail.
        try FileManager.default.setAttributes([.posixPermissions: 0o770], ofItemAtPath: unsafeParent.path)
        #expect(!WhisperCppLocator.isTrustedLocalFile(binary, requireExecutable: true))

        // Symlinked binary rejected when allowSymlink == false.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unsafeParent.path)
        let symlink = safeChild.appendingPathComponent("brew-link")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: binary)
        #expect(WhisperCppLocator.isTrustedLocalFile(symlink, requireExecutable: true, allowSymlink: true))
        #expect(!WhisperCppLocator.isTrustedLocalFile(symlink, requireExecutable: true, allowSymlink: false))

        // /tmp resolves to world-writable /private/tmp and must be rejected.
        #expect(!WhisperCppLocator.isTrustedDirectory("/tmp"))
    }

    private func expectInvalidResponse(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            Issue.record("expected TranslationError.invalidResponse")
        } catch let error as TranslationError {
            guard case .invalidResponse = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}

private actor HardeningStreamTransport: HTTPTransport {
    let statusCode: Int
    let chunks: [Data]

    init(statusCode: Int, chunks: [Data]) {
        self.statusCode = statusCode
        self.chunks = chunks
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        HTTPResponse(statusCode: statusCode, headers: [:], body: Data())
    }

    func sendStreaming(
        _ request: URLRequest,
        onChunk: @escaping @Sendable (Data) async -> Void
    ) async throws -> HTTPResponse {
        for chunk in chunks {
            await onChunk(chunk)
        }
        return HTTPResponse(statusCode: statusCode, headers: [:], body: Data())
    }
}

private actor ScriptedTransport: HTTPTransport {
    enum Step: Sendable {
        case response(HTTPResponse)
        case error(any Error)
    }

    private var steps: [Step]
    private(set) var callCount = 0
    private(set) var paths: [String] = []

    init(steps: [Step]) {
        self.steps = steps
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        callCount += 1
        if let path = request.url?.path {
            paths.append(path)
        }
        guard !steps.isEmpty else {
            throw HTTPTransportError.networkFailure
        }
        switch steps.removeFirst() {
        case .response(let response):
            return response
        case .error(let error):
            throw error
        }
    }

    func sendStreaming(
        _ request: URLRequest,
        onChunk _: @escaping @Sendable (Data) async -> Void
    ) async throws -> HTTPResponse {
        try await send(request)
    }
}

private actor SleepRecorder {
    private(set) var delays: [TimeInterval] = []
    func record(_ seconds: TimeInterval) { delays.append(seconds) }
}

private struct HardeningCredentials: CredentialStoring {
    let value: String?
    func save(apiKey: String) throws {}
    func read() throws -> String? { value }
    func delete() throws {}
}

private struct ThrowingCredentials: CredentialStoring {
    func save(apiKey: String) throws {}
    func read() throws -> String? { throw CredentialStoreError.keychainFailure(status: -25308) }
    func delete() throws {}
}

private actor SlowCancellableBackend: TranslationBackend {
    let kind: BackendKind = .local
    let delay: Duration
    private(set) var startedCount = 0
    private(set) var cancelledCount = 0

    init(delay: Duration) {
        self.delay = delay
    }

    func healthCheck() async -> BackendHealth {
        BackendHealth(status: .healthy, message: "ok")
    }

    func lightweightHealthCheck() async -> BackendHealth {
        BackendHealth(status: .healthy, message: "light-ok")
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        startedCount += 1
        do {
            try await Task.sleep(for: delay)
            try Task.checkCancellation()
        } catch is CancellationError {
            cancelledCount += 1
            throw CancellationError()
        }
        return TranslationResult(
            windowRevision: request.windowRevision,
            translations: request.items.map {
                Translation(segmentId: $0.id, simplifiedChineseText: "译:\($0.sourceText)")
            }
        )
    }
}
