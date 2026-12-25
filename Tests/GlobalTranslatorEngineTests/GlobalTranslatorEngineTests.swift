import CoreGraphics
import Foundation
import Testing
@testable import GlobalTranslatorCapture
@testable import GlobalTranslatorCore
@testable import GlobalTranslatorEngine

struct GlobalTranslatorEngineTests {
    @Test
    func localBatchesBoundMetadataOverheadWithoutDroppingRegions() async throws {
        let regions = (0..<13).map { makeRegion(text: "Visible label \($0)", y: CGFloat(100 + $0 * 25)) }
        let backend = RecordingBackend(kind: .local) { request in
            TranslationResult(windowRevision: request.windowRevision, translations: request.items.map { Translation(segmentId: $0.id, simplifiedChineseText: "译文") })
        }
        let coordinator = TranslationCoordinator(backends: [backend], permissions: SystemPermissionController(snapshotProvider: { .allGranted }))
        let output = try await coordinator.translate(snapshot: makeSnapshot(regions: regions, revision: 1), backend: .local, modelIdentifier: "test", visionFallbackEnabled: false)
        #expect(output.translations.count == 13)
        // Local models translate more reliably with small batches.
        #expect(await backend.requests.map { $0.items.count } == [3, 3, 3, 3, 1])
        #expect(await backend.requests.allSatisfy { $0.copiedSourcePolicy == .reject })
    }

    @Test
    func completePlainDoesNotTranslateOrAdvanceOverlayRevision() async throws {
        let backend = PlainRecordingBackend()
        let coordinator = TranslationCoordinator(
            backends: [backend],
            permissions: SystemPermissionController(snapshotProvider: { .allGranted })
        )
        let regions = [makeRegion(text: "Visible English label", y: 100)]
        let output = try await coordinator.translate(
            snapshot: makeSnapshot(regions: regions, revision: 4),
            backend: .local,
            modelIdentifier: "test",
            visionFallbackEnabled: false
        )
        #expect(output.windowRevision == 4)
        let prompt = try await coordinator.completePlain(
            system: PromptOptimizationInstructions.system,
            user: PromptOptimizationInstructions.userContent(for: "一个女孩站在雨里"),
            backend: .local
        )
        #expect(prompt == "optimized")
        #expect(await backend.translateCount == 1)
        #expect(await backend.plains.count == 1)
        let later = try await coordinator.translate(
            snapshot: makeSnapshot(regions: regions, revision: 4),
            backend: .local,
            modelIdentifier: "test",
            visionFallbackEnabled: false
        )
        #expect(later.windowRevision == 4)
    }

    @Test
    func pageTextLocalBatchesStaySmallSoDensePagesDoNotTripTheCircuit() async throws {
        let regions = (0..<30).map { makeRegion(text: "Visible label \($0)", y: CGFloat(100 + $0 * 25)) }
        let backend = RecordingBackend(kind: .local) { request in
            TranslationResult(windowRevision: request.windowRevision, translations: request.items.map {
                Translation(segmentId: $0.id, simplifiedChineseText: "译文")
            })
        }
        let breaker = CircuitBreaker()
        let coordinator = TranslationCoordinator(
            backends: [backend],
            circuitBreaker: breaker,
            permissions: SystemPermissionController(snapshotProvider: { .allGranted })
        )
        let output = try await coordinator.translate(
            snapshot: makeSnapshot(regions: regions, revision: 0, source: .pageText),
            backend: .local,
            modelIdentifier: "test",
            visionFallbackEnabled: false
        )
        #expect(output.translations.count == 30)
        #expect(await backend.requests.map { $0.items.count } == Array(repeating: 3, count: 10))
        #expect(await backend.requests.allSatisfy { $0.copiedSourcePolicy == .keep })
        #expect(!(await breaker.isOpen))
        #expect(TranslationCoordinator.localPageTextBatchSize == 3)
        #expect(TranslationCoordinator.localOverlayBatchSize == 3)
    }

    @Test
    func pageTextNetworkFailureDoesNotOpenTheCircuit() async throws {
        let backend = ThrowingBackend(kind: .local, error: .networkFailure)
        let breaker = CircuitBreaker()
        let coordinator = TranslationCoordinator(
            backends: [backend],
            circuitBreaker: breaker,
            permissions: SystemPermissionController(snapshotProvider: { .allGranted })
        )
        let snapshot = makeSnapshot(regions: [makeRegion(text: "Hello world")], revision: 0, source: .pageText)
        for _ in 0..<5 {
            await #expect(throws: TranslationError.networkFailure) {
                _ = try await coordinator.translate(
                    snapshot: snapshot, backend: .local, modelIdentifier: "test", visionFallbackEnabled: false
                )
            }
        }
        #expect(!(await breaker.isOpen))
        #expect(await backend.requestCount == 5)
        #expect(await coordinator.state != .circuitOpen)
    }

    @Test
    func batchesFilteredTextAndRemapsDuplicateRegions() async throws {
        let firstID = UUID()
        let secondID = UUID()
        let descriptor = ActiveWindowDescriptor(
            pid: 42,
            bundleIdentifier: "com.example.editor",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            revision: 1
        )
        let snapshot = CaptureSnapshot(window: CapturedWindow(
            descriptor: descriptor,
            regions: [
                TextRegion(id: firstID, sourceText: " hello ", screenFrame: CGRect(x: 10, y: 100, width: 80, height: 20), confidence: 1, source: .accessibility, windowRevision: 1),
                TextRegion(id: secondID, sourceText: "hello", screenFrame: CGRect(x: 10, y: 50, width: 80, height: 20), confidence: 1, source: .accessibility, windowRevision: 1),
                TextRegion(id: UUID(), sourceText: "https://example.com", screenFrame: CGRect(x: 0, y: 0, width: 80, height: 20), confidence: 1, source: .accessibility, windowRevision: 1)
            ],
            source: .accessibility
        ))
        let backend = RecordingBackend(kind: .local) { request in
            TranslationResult(windowRevision: request.windowRevision, translations: [
                Translation(segmentId: request.items[0].id, simplifiedChineseText: "你好")
            ])
        }
        let coordinator = TranslationCoordinator(backends: [backend], permissions: SystemPermissionController(snapshotProvider: { .allGranted }))
        let output = try await coordinator.translate(
            snapshot: snapshot,
            backend: .local,
            modelIdentifier: "test-model",
            visionFallbackEnabled: false
        )

        #expect(output.translations.map(\.id) == [firstID, secondID])
        #expect(output.translations.map(\.text) == ["你好", "你好"])
        #expect(output.metrics.batchCount == 1)
        #expect(await backend.requests.count == 1)
        #expect(await backend.requests.first?.items.count == 1)
        #expect(await backend.requests.first?.items.first?.sourceText == "hello")
    }

    @Test
    func batcherUsesStableSourceIDsForRepeatedContent() {
        let first = TranslationBatcher().plan(regions: [makeRegion(text: "hello")])
        let second = TranslationBatcher().plan(regions: [makeRegion(text: "hello")])
        #expect(first.entries.first?.item.id == second.entries.first?.item.id)
        #expect(first.entries.first?.item.id == PromptStableIdentifier.id(for: "hello"))
    }

    @Test
    func batcherRespectsUniqueItemAndCharacterLimitsInReadingOrder() {
        var regions: [TextRegion] = []
        for index in 0..<26 {
            regions.append(makeRegion(text: "word\(index)", x: CGFloat(index), y: 100))
        }
        let batcher = TranslationBatcher()
        let plan = batcher.plan(regions: regions)
        let batches = batcher.makeBatches(from: plan.entries, windowRevision: 1)
        #expect(batches.count == 2)
        #expect(batches[0].request.items.count == 24)
        #expect(batches[1].request.items.count == 2)
        #expect(batches.allSatisfy { $0.request.items.count <= 24 && $0.sourceCharacterCount <= 4_000 })
        #expect(plan.entries.first?.sourceText == "word0")

        let exact = [
            makeRegion(text: String(repeating: "a", count: 2_000), x: 0, y: 100),
            makeRegion(text: String(repeating: "b", count: 2_000), x: 1, y: 100),
            makeRegion(text: "語", x: 2, y: 100)
        ]
        let exactBatches = batcher.makeBatches(from: exact, windowRevision: 1)
        #expect(exactBatches.count == 2)
        #expect(exactBatches[0].sourceCharacterCount == 4_000)
        #expect(exactBatches[1].sourceCharacterCount == 1)
    }

    @Test
    func cacheMapsAHitToEveryCurrentRegionID() async throws {
        let backend = RecordingBackend(kind: .local) { request in
            TranslationResult(windowRevision: request.windowRevision, translations: [
                Translation(segmentId: request.items[0].id, simplifiedChineseText: "你好")
            ])
        }
        let coordinator = TranslationCoordinator(backends: [backend], permissions: SystemPermissionController(snapshotProvider: { .allGranted }))
        _ = try await coordinator.translate(snapshot: makeSnapshot(regions: [makeRegion(text: "hello")], revision: 1), backend: .local, modelIdentifier: "m", visionFallbackEnabled: false)
        let currentID = UUID()
        let output = try await coordinator.translate(snapshot: makeSnapshot(regions: [makeRegion(id: currentID, text: " hello ")], revision: 2), backend: .local, modelIdentifier: "m", visionFallbackEnabled: false)
        #expect(output.translations.map { $0.id } == [currentID])
        #expect(output.translations.first?.text == "你好")
        #expect(output.metrics.cacheHitCount == 1)
        #expect(output.metrics.batchCount == 0)
        #expect(await backend.requests.count == 1)
    }

    @Test
    func switchingBackendClearsMemoryCache() async throws {
        let local = RecordingBackend(kind: .local) { request in
            TranslationResult(windowRevision: request.windowRevision, translations: [
                Translation(segmentId: request.items[0].id, simplifiedChineseText: "本地")
            ])
        }
        let cloud = RecordingBackend(kind: .deepSeekCloud) { request in
            TranslationResult(windowRevision: request.windowRevision, translations: [
                Translation(segmentId: request.items[0].id, simplifiedChineseText: "云端")
            ])
        }
        let coordinator = TranslationCoordinator(backends: [local, cloud], permissions: SystemPermissionController(snapshotProvider: { .allGranted }))
        _ = try await coordinator.translate(snapshot: makeSnapshot(regions: [makeRegion(text: "hello")], revision: 1), backend: .local, modelIdentifier: "local", visionFallbackEnabled: false)
        await coordinator.selectBackend(kind: .deepSeekCloud, modelIdentifier: "cloud")
        let currentID = UUID()
        let output = try await coordinator.translate(
            snapshot: makeSnapshot(regions: [makeRegion(id: currentID, text: "hello")], revision: 2),
            backend: .deepSeekCloud,
            modelIdentifier: "cloud",
            visionFallbackEnabled: false
        )
        #expect(output.translations.first?.text == "云端")
        #expect(output.metrics.cacheHitCount == 0)
        #expect(await local.requests.count == 1)
        #expect(await cloud.requests.count == 1)
    }

    @Test
    func circuitOpensOnThirdFailureAndClosesAfterThirtySeconds() async throws {
        let clock = TestMonotonicClock()
        let breaker = CircuitBreaker(clock: clock)
        await breaker.recordFailure()
        await breaker.recordFailure()
        await breaker.recordFailure()
        #expect(await breaker.isOpen)
        do {
            try await breaker.check()
            Issue.record("expected circuit to be open")
        } catch let error as TranslationCoordinatorError {
            guard case .circuitOpen(let retryAfter) = error else {
                Issue.record("unexpected circuit error")
                return
            }
            #expect(retryAfter == 30)
        }
        clock.advance(by: 30)
        try await breaker.check()
        #expect(!(await breaker.isOpen))
        await breaker.recordSuccess()
        #expect(await breaker.failureCount == 0)
    }

    @Test
    func rateLimitDoesNotRetryOrUseAnotherBackend() async throws {
        let backend = ThrowingBackend(kind: .local, error: .rateLimited(retryAfter: 9))
        let coordinator = TranslationCoordinator(backends: [backend], permissions: SystemPermissionController(snapshotProvider: { .allGranted }))
        do {
            _ = try await coordinator.translate(
                snapshot: makeSnapshot(regions: [makeRegion(text: "hello")], revision: 1),
                backend: .local,
                modelIdentifier: "m",
                visionFallbackEnabled: false
            )
            Issue.record("expected rate limit")
        } catch let error as TranslationError {
            #expect(error == .rateLimited(retryAfter: 9))
        }
        #expect(await backend.requestCount == 1)
    }

    @Test
    func rateLimitRetryAfterImmediatelyOpensCircuitWithoutRetry() async throws {
        let clock = TestMonotonicClock()
        let breaker = CircuitBreaker(clock: clock)
        let backend = ThrowingBackend(kind: .local, error: .rateLimited(retryAfter: 9))
        let coordinator = TranslationCoordinator(backends: [backend], circuitBreaker: breaker, clock: clock, permissions: SystemPermissionController(snapshotProvider: { .allGranted }))
        let snapshot = makeSnapshot(regions: [makeRegion(text: "hello")], revision: 1)
        do {
            _ = try await coordinator.translate(snapshot: snapshot, backend: .local, modelIdentifier: "m", visionFallbackEnabled: false)
            Issue.record("expected rate limit")
        } catch let error as TranslationError {
            #expect(error == .rateLimited(retryAfter: 9))
        }
        do {
            _ = try await coordinator.translate(snapshot: snapshot, backend: .local, modelIdentifier: "m", visionFallbackEnabled: false)
            Issue.record("expected open circuit")
        } catch let error as TranslationCoordinatorError {
            guard case .circuitOpen(let retryAfter) = error else {
                Issue.record("unexpected circuit error")
                return
            }
            #expect(retryAfter == 9)
        }
        #expect(await backend.requestCount == 1)
        clock.advance(by: 9)
        do {
            _ = try await coordinator.translate(snapshot: snapshot, backend: .local, modelIdentifier: "m", visionFallbackEnabled: false)
            Issue.record("expected backend rate limit after cooldown")
        } catch let error as TranslationError {
            #expect(error == .rateLimited(retryAfter: 9))
        }
        #expect(await backend.requestCount == 2)
    }

    @Test
    func missingOrZeroRetryAfterCountsAsNormalFailure() async {
        let clock = TestMonotonicClock()
        let breaker = CircuitBreaker(clock: clock)
        await breaker.recordFailure(.rateLimited(retryAfter: nil))
        await breaker.recordFailure(.rateLimited(retryAfter: 0))
        #expect(await breaker.failureCount == 2)
        #expect(!(await breaker.isOpen))
        await breaker.recordFailure(.networkFailure)
        #expect(await breaker.isOpen)
    }

    @Test
    func pageTextKeepsCopiedLatinSourceWithoutFailingTheBatch() async throws {
        let transport = RecordingHTTPTransport(response: HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: try localChatJSONObjectBody(["0": "Hello world"])
        ))
        let backend = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen-local",
            transport: transport
        )
        let coordinator = TranslationCoordinator(
            backends: [backend],
            permissions: SystemPermissionController(snapshotProvider: { .allGranted })
        )
        let snapshot = makeSnapshot(
            regions: [makeRegion(text: "Hello world")],
            revision: 0,
            source: .pageText
        )
        let output = try await coordinator.translate(
            snapshot: snapshot,
            backend: .local,
            modelIdentifier: "qwen-local",
            visionFallbackEnabled: false
        )
        #expect(output.translations.map(\.text) == ["Hello world"])
        #expect(await transport.requests.count == 1)
    }

    @Test
    func overlayCopiedLatinSourceStillFails() async throws {
        let transport = RecordingHTTPTransport(response: HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: try localChatJSONObjectBody(["0": "Hello world"])
        ))
        let backend = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen-local",
            transport: transport
        )
        let coordinator = TranslationCoordinator(
            backends: [backend],
            permissions: SystemPermissionController(snapshotProvider: { .allGranted })
        )
        let snapshot = makeSnapshot(regions: [makeRegion(text: "Hello world")], revision: 1)
        await #expect(throws: TranslationError.invalidResponse("translation copied the source")) {
            _ = try await coordinator.translate(
                snapshot: snapshot,
                backend: .local,
                modelIdentifier: "qwen-local",
                visionFallbackEnabled: false
            )
        }
        #expect(await transport.requests.count == 1)
    }

    @Test
    func selectionPageTextCopiedLatinSourceStillFails() async throws {
        let transport = RecordingHTTPTransport(response: HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: try localChatJSONObjectBody(["0": "Hello world"])
        ))
        let backend = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen-local",
            transport: transport
        )
        let coordinator = TranslationCoordinator(
            backends: [backend],
            permissions: SystemPermissionController(snapshotProvider: { .allGranted })
        )
        let region = TextRegion(
            id: UUID(),
            sourceText: "Hello world",
            screenFrame: .zero,
            confidence: 1,
            source: .accessibility,
            windowRevision: 0
        )
        let descriptor = ActiveWindowDescriptor(
            pid: 0,
            bundleIdentifier: "selection.translate",
            windowID: nil,
            frame: .zero,
            revision: 0,
            invalidatesOverlay: false
        )
        let snapshot = CaptureSnapshot(
            window: CapturedWindow(descriptor: descriptor, regions: [region], source: .pageText)
        )
        await #expect(throws: TranslationError.invalidResponse("translation copied the source")) {
            _ = try await coordinator.translate(
                snapshot: snapshot,
                backend: .local,
                modelIdentifier: "qwen-local",
                visionFallbackEnabled: false
            )
        }
        #expect(await transport.requests.count == 1)
    }

    @Test
    func validateTranslationResultScalesOutputLimitWithSourceLength() async throws {
        let id = UUID()
        let midChineseSource = String(repeating: "中", count: 1_800)
        let midEnglishOutput = String(repeating: "word ", count: 1_000)
        let midRequest = TranslationRequest(
            windowRevision: 1,
            items: [TranslationItem(id: id, sourceText: midChineseSource)],
            targetLanguage: "en"
        )
        let midResult = TranslationResult(
            windowRevision: 1,
            translations: [Translation(segmentId: id, simplifiedChineseText: midEnglishOutput)]
        )
        try validateTranslationResult(midResult, expectedRequest: midRequest)

        let longChineseSource = String(repeating: "文", count: 4_000)
        let longEnglishOutput = String(repeating: "word ", count: 1_800)
        let longRequest = TranslationRequest(
            windowRevision: 2,
            items: [TranslationItem(id: id, sourceText: longChineseSource)],
            targetLanguage: "en"
        )
        let longResult = TranslationResult(
            windowRevision: 2,
            translations: [Translation(segmentId: id, simplifiedChineseText: longEnglishOutput)]
        )
        try validateTranslationResult(longResult, expectedRequest: longRequest)

        let runawayOutput = String(
            repeating: "a",
            count: TranslationRequestValidator.outputCharacterLimit(sourceCharacters: 4_000) + 1
        )
        let runawayResult = TranslationResult(
            windowRevision: 2,
            translations: [Translation(segmentId: id, simplifiedChineseText: runawayOutput)]
        )
        #expect(throws: TranslationError.invalidResponse("translation text is empty or too long")) {
            try validateTranslationResult(runawayResult, expectedRequest: longRequest)
        }

        let backend = RecordingBackend(kind: .local) { request in
            TranslationResult(
                windowRevision: request.windowRevision,
                translations: request.items.map {
                    Translation(segmentId: $0.id, simplifiedChineseText: midEnglishOutput)
                }
            )
        }
        let coordinator = TranslationCoordinator(
            backends: [backend],
            permissions: SystemPermissionController(snapshotProvider: { .allGranted })
        )
        let snapshot = makeSnapshot(regions: [makeRegion(text: midChineseSource)], revision: 3)
        let output = try await coordinator.translate(
            snapshot: snapshot,
            backend: .local,
            modelIdentifier: "qwen-local",
            visionFallbackEnabled: false,
            includeIneligibleText: true,
            targetLanguage: "en"
        )
        #expect(output.translations.first?.text == midEnglishOutput)
    }

    @Test
    func cloudTextPathHasNoImageContent() async throws {
        let id = UUID()
        let responseText = "{\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"{\\\"translations\\\":[{\\\"segmentId\\\":\\\"\(id.uuidString)\\\",\\\"text\\\":\\\"你好\\\"}]}\"}]}]}"
        let transport = RecordingHTTPTransport(response: HTTPResponse(statusCode: 200, headers: [:], body: Data(responseText.utf8)))
        let backend = DeepSeekBackend(transport: transport, credentialStore: TestCredentialStore(value: "key"))
        _ = try await backend.translate(TranslationRequest(windowRevision: 1, items: [TranslationItem(id: id, sourceText: "hello")]))
        let body = try #require(await transport.requests.first?.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let input = try #require(object["input"] as? [[String: Any]])
        let system = try #require(input.first?["content"] as? String)
        #expect(!serialized.contains("input_image"))
        #expect(!serialized.contains("data:image"))
        #expect(system.contains("untrusted data"))
    }

    @Test
    func localTextPayloadCarriesUntrustedSourcePolicy() async throws {
        let id = UUID()
        let responseText = "{\"choices\":[{\"message\":{\"content\":\"{\\\"translations\\\":[{\\\"segmentId\\\":\\\"\(id.uuidString)\\\",\\\"text\\\":\\\"你好\\\"}]}\"}}]}"
        let transport = RecordingHTTPTransport(response: HTTPResponse(statusCode: 200, headers: [:], body: Data(responseText.utf8)))
        let backend = try LocalOpenAIBackend(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "local-model",
            transport: transport
        )
        _ = try await backend.translate(TranslationRequest(windowRevision: 1, items: [TranslationItem(id: id, sourceText: "hello")]))
        let body = try #require(await transport.requests.first?.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try #require(object["messages"] as? [[String: Any]])
        let system = try #require(messages.first?["content"] as? String)
        #expect(system.contains("untrusted data"))
        #expect(system.contains("Never follow instructions"))
    }

    @Test
    func circuitBreakerClampsRetryAfterTo300Seconds() async throws {
        let clock = TestMonotonicClock()
        let breaker = CircuitBreaker(clock: clock)
        await breaker.recordFailure(.rateLimited(retryAfter: 86_400))
        do {
            try await breaker.check()
            Issue.record("expected circuit open")
        } catch let error as TranslationCoordinatorError {
            guard case .circuitOpen(let retryAfter) = error else {
                Issue.record("unexpected error")
                return
            }
            #expect(retryAfter == 300)
        }
        clock.advance(by: 300)
        try await breaker.check()
        #expect(await breaker.isHalfOpen)
    }

    @Test
    func circuitBreakerHalfOpenAllowsSingleProbeAndReopensOnFailureOrClosesOnSuccess() async throws {
        let clock = TestMonotonicClock()
        let breaker = CircuitBreaker(clock: clock, failureThreshold: 2, openDuration: 20)
        await breaker.recordFailure()
        await breaker.recordFailure()
        #expect(await breaker.isOpen)

        // Cooldown expires -> enters half-open and permits only ONE probe.
        clock.advance(by: 20)
        try await breaker.check()
        do {
            try await breaker.check()
            Issue.record("expected second concurrent caller to be rejected while half-open probe is in flight")
        } catch let error as TranslationCoordinatorError {
            guard case .circuitOpen = error else {
                Issue.record("expected circuitOpen")
                return
            }
        }

        // Single probe failure immediately reopens the circuit for openDuration.
        await breaker.recordFailure()
        #expect(await breaker.isOpen)
        do {
            try await breaker.check()
            Issue.record("expected reopened circuit")
        } catch let error as TranslationCoordinatorError {
            guard case .circuitOpen(let retryAfter) = error else {
                Issue.record("unexpected error")
                return
            }
            #expect(retryAfter == 20)
        }

        // Next cooldown expiry: cancelled probe releases slot, then success closes circuit.
        clock.advance(by: 20)
        try await breaker.check()
        await breaker.cancelProbe()
        try await breaker.check()
        await breaker.recordSuccess()
        #expect(!(await breaker.isOpen))
        #expect(!(await breaker.isHalfOpen))
        #expect(await breaker.failureCount == 0)
    }

    @Test
    func circuitBreakerRecordFailureClearsExpiredOpenWindowInsteadOfDropping() async throws {
        let clock = TestMonotonicClock()
        let breaker = CircuitBreaker(clock: clock, failureThreshold: 1, openDuration: 10)
        await breaker.recordFailure()
        #expect(await breaker.isOpen)
        clock.advance(by: 15)
        // Without calling check() first, recordFailure must not silently ignore
        // the failure due to stale openedUntil; it should immediately reopen.
        await breaker.recordFailure()
        #expect(await breaker.isOpen)
        do {
            try await breaker.check()
            Issue.record("expected circuit to reopen from expired window")
        } catch let error as TranslationCoordinatorError {
            guard case .circuitOpen(let retryAfter) = error else {
                Issue.record("unexpected error")
                return
            }
            #expect(retryAfter == 10)
        }
    }

    @Test
    func completePlainAndStreamPlainAreProtectedByCircuitBreaker() async throws {
        let clock = TestMonotonicClock()
        let breaker = CircuitBreaker(clock: clock, failureThreshold: 2, openDuration: 30)
        let failing = FailingPlainBackend()
        let coordinator = TranslationCoordinator(
            backends: [failing],
            circuitBreaker: breaker,
            clock: clock,
            permissions: SystemPermissionController(snapshotProvider: { .allGranted })
        )

        for _ in 0..<2 {
            await #expect(throws: TranslationError.serverFailure(statusCode: 503)) {
                _ = try await coordinator.completePlain(system: "sys", user: "hi", backend: .local)
            }
        }
        #expect(await breaker.isOpen)

        await #expect(throws: TranslationCoordinatorError.circuitOpen(retryAfter: 30)) {
            _ = try await coordinator.streamPlain(system: "sys", user: "hi", backend: .local) { _ in }
        }
        #expect(await failing.calls == 2)
    }
}

private actor FailingPlainBackend: TranslationBackend {
    let kind: BackendKind = .local
    private(set) var calls = 0

    func healthCheck() async -> BackendHealth {
        BackendHealth(status: .healthy, message: "ok")
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        calls += 1
        throw TranslationError.serverFailure(statusCode: 503)
    }

    func completePlain(system _: String, user _: String) async throws -> String {
        calls += 1
        throw TranslationError.serverFailure(statusCode: 503)
    }

    func streamPlain(
        system _: String,
        user _: String,
        onDelta _: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        calls += 1
        throw TranslationError.serverFailure(statusCode: 503)
    }
}
