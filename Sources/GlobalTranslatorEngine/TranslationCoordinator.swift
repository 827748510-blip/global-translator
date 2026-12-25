import Foundation
import GlobalTranslatorCapture
import GlobalTranslatorCore

public actor TranslationCoordinator {
    /// Overlay labels: a few short strings per Ollama call.
    nonisolated public static let localOverlayBatchSize = 3
    /// Extension/page text: keep aligned with `extension/content.js`
    /// `CHUNK_SIZE`. With serialized Ollama, `json_object`, and a low
    /// `max_tokens`, 3 short strings in one call beat 1×N schema round-trips
    /// without the 30-item hang that opened the circuit (PR #2).
    nonisolated public static let localPageTextBatchSize = 3

    public let cache: TranslationCache
    public let circuitBreaker: CircuitBreaker
    public let batcher: TranslationBatcher

    private let backends: [BackendKind: any TranslationBackend]
    private let targetLanguage: String
    private let clock: any MonotonicClock
    private let eventSink: EngineEventSink?
    private let permissions: any PermissionControlling
    private let revisionGate = RevisionGate()

    private var selectedKind: BackendKind?
    private var selectedModelIdentifier: String?
    private var latestRevision: UInt64 = 0
    private var configurationGeneration: UInt64 = 0
    private var _state: EngineState = .off

    public init(
        backends: [any TranslationBackend],
        cache: TranslationCache = TranslationCache(),
        circuitBreaker: CircuitBreaker? = nil,
        batcher: TranslationBatcher = TranslationBatcher(),
        targetLanguage: String = "zh-Hans",
        clock: any MonotonicClock = SystemMonotonicClock(),
        eventSink: EngineEventSink? = nil,
        permissions: any PermissionControlling = SystemPermissionController()
    ) {
        var backendMap: [BackendKind: any TranslationBackend] = [:]
        for backend in backends where backendMap[backend.kind] == nil {
            backendMap[backend.kind] = backend
        }
        self.backends = backendMap
        self.cache = cache
        self.clock = clock
        self.circuitBreaker = circuitBreaker ?? CircuitBreaker(clock: clock)
        self.batcher = batcher
        self.targetLanguage = targetLanguage
        self.eventSink = eventSink
        self.permissions = permissions
    }

    public var state: EngineState {
        _state
    }

    public func selectBackend(kind: BackendKind, modelIdentifier: String) async {
        await switchSelection(kind: kind, modelIdentifier: modelIdentifier)
        if backends[kind] == nil || modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            setState(.backendError)
        } else if _state != .translating {
            setState(.listening)
        }
    }

    public func clearCache() async {
        configurationGeneration &+= 1
        await cancelPendingRequests()
        await cache.removeAll()
        await circuitBreaker.reset()
    }

    public func cancelPendingRequests() async {
        for backend in backends.values { await backend.cancelOutstandingRequests() }
    }

    /// Plain completion for 优化提示词 / 划词回退. Protected by the shared
    /// circuit breaker without touching overlay revision gates or cache.
    public func completePlain(
        system: String,
        user: String,
        backend kind: BackendKind
    ) async throws -> String {
        try await completePlain(system: system, user: user, backend: kind, options: .default)
    }

    public func completePlain(
        system: String,
        user: String,
        backend kind: BackendKind,
        options: PlainCompletionOptions
    ) async throws -> String {
        try Task.checkCancellation()
        let trimmedSystem = system.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSystem.isEmpty, !trimmedUser.isEmpty else {
            throw TranslationError.invalidRequest("plain completion is empty")
        }
        guard let backend = backends[kind] else {
            throw TranslationCoordinatorError.backendNotConfigured(kind)
        }
        try await circuitBreaker.check()
        do {
            let text = try await backend.completePlain(system: trimmedSystem, user: trimmedUser, options: options)
            await circuitBreaker.recordSuccess()
            return text
        } catch is CancellationError {
            await circuitBreaker.cancelProbe()
            throw CancellationError()
        } catch let error as TranslationError {
            if case .invalidRequest = error {
                await circuitBreaker.cancelProbe()
            } else {
                await circuitBreaker.recordFailure(error)
            }
            throw error
        } catch {
            await circuitBreaker.recordFailure(.networkFailure)
            throw error
        }
    }

    public func streamPlain(
        system: String,
        user: String,
        backend kind: BackendKind,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        try await streamPlain(system: system, user: user, backend: kind, options: .default, onDelta: onDelta)
    }

    public func streamPlain(
        system: String,
        user: String,
        backend kind: BackendKind,
        options: PlainCompletionOptions,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        let trimmedSystem = system.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSystem.isEmpty, !trimmedUser.isEmpty else {
            throw TranslationError.invalidRequest("plain completion is empty")
        }
        guard let backend = backends[kind] else {
            throw TranslationCoordinatorError.backendNotConfigured(kind)
        }
        try await circuitBreaker.check()
        do {
            let text = try await backend.streamPlain(
                system: trimmedSystem,
                user: trimmedUser,
                options: options,
                onDelta: onDelta
            )
            await circuitBreaker.recordSuccess()
            return text
        } catch is CancellationError {
            await circuitBreaker.cancelProbe()
            throw CancellationError()
        } catch let error as TranslationError {
            if case .invalidRequest = error {
                await circuitBreaker.cancelProbe()
            } else {
                await circuitBreaker.recordFailure(error)
            }
            throw error
        } catch {
            await circuitBreaker.recordFailure(.networkFailure)
            throw error
        }
    }

    public func cachedPlainTranslation(
        source: String,
        backend kind: BackendKind,
        model: String,
        targetLanguage: String,
        cacheScope: String
    ) async -> String? {
        let key = TranslationCacheKey(
            source: source,
            backend: kind,
            model: model,
            targetLanguage: targetLanguage,
            sourceLanguage: nil,
            cacheScope: cacheScope
        )
        return await cache.value(for: key)
    }

    public func storePlainTranslation(
        _ translated: String,
        source: String,
        backend kind: BackendKind,
        model: String,
        targetLanguage: String,
        cacheScope: String
    ) async {
        let key = TranslationCacheKey(
            source: source,
            backend: kind,
            model: model,
            targetLanguage: targetLanguage,
            sourceLanguage: nil,
            cacheScope: cacheScope
        )
        await cache.insert(translated, for: key)
    }

    nonisolated func invalidate(revision: UInt64) {
        revisionGate.mark(revision)
    }

    public func translate(
        snapshot: CaptureSnapshot,
        backend kind: BackendKind,
        modelIdentifier: String,
        visionFallbackEnabled: Bool = false
    ) async throws -> EngineOutput {
        try await translate(
            snapshot: snapshot,
            backend: kind,
            modelIdentifier: modelIdentifier,
            visionFallbackEnabled: visionFallbackEnabled,
            includeIneligibleText: false
        )
    }

    public func translate(
        snapshot: CaptureSnapshot,
        backend kind: BackendKind,
        modelIdentifier: String,
        visionFallbackEnabled _: Bool = false,
        includeIneligibleText: Bool,
        targetLanguage: String? = nil
    ) async throws -> EngineOutput {
        let effectiveTargetLanguage = targetLanguage ?? self.targetLanguage
        try Task.checkCancellation()
        try validateCapturePermission(snapshot)
        let model = modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            setState(.backendError)
            emit(.failed(status: .invalidConfiguration))
            throw TranslationCoordinatorError.invalidModel
        }
        guard let backend = backends[kind] else {
            setState(.backendError)
            emit(.failed(status: .invalidConfiguration))
            throw TranslationCoordinatorError.backendNotConfigured(kind)
        }

        let generationBeforeSelection = configurationGeneration
        let selectionChanged = selectedKind != kind || selectedModelIdentifier != model
        await switchSelection(kind: kind, modelIdentifier: model)
        let generation = configurationGeneration
        let expectedGeneration = selectionChanged ? generationBeforeSelection &+ 1 : generationBeforeSelection
        guard generation == expectedGeneration,
              selectedKind == kind,
              selectedModelIdentifier == model else {
            emit(.failed(status: .cancelled))
            throw TranslationCoordinatorError.staleRevision
        }
        let revision = snapshot.descriptor.revision
        guard revision >= latestRevision else {
            emit(.failed(status: .cancelled))
            throw TranslationCoordinatorError.staleRevision
        }
        latestRevision = revision
        revisionGate.mark(revision)
        setState(.translating)
        emit(.snapshotReceived(regionCount: snapshot.regions.count, windowRevision: revision))
        let startedAt = clock.now()

        let sourceLanguage = snapshot.source == .pageText ? snapshot.sourceLanguage : nil
        let copiedPolicyTag = Self.copiedSourcePolicy(for: snapshot) == .keep ? "keep" : "reject"
        let effectiveCacheScope = [snapshot.cacheScope, copiedPolicyTag].compactMap { $0 }.joined(separator: "|")
        let plan = batcher.plan(regions: snapshot.regions, requireTranslatable: !includeIneligibleText, sourceLanguage: sourceLanguage)
        var textByRegionID: [UUID: String] = [:]
        textByRegionID.reserveCapacity(plan.orderedRegions.count)
        var pendingEntries: [TranslationBatchEntry] = []
        pendingEntries.reserveCapacity(plan.entries.count)
        var cacheHitCount = 0
        let entryKeys = plan.entries.map {
            TranslationCacheKey(
                source: $0.sourceText,
                backend: kind,
                model: model,
                targetLanguage: effectiveTargetLanguage,
                sourceLanguage: sourceLanguage,
                cacheScope: effectiveCacheScope
            )
        }
        let cachedValues = await cache.values(for: entryKeys)
        try ensureCurrent(revision: revision, generation: generation)
        for (entry, key) in zip(plan.entries, entryKeys) {
            if let cached = cachedValues[key] {
                for region in entry.regions {
                    textByRegionID[region.id] = cached
                }
                cacheHitCount += entry.regions.count
            } else {
                pendingEntries.append(entry)
            }
        }

        let requestBatcher: TranslationBatcher
        if kind == .local {
            let localMaximum = snapshot.source == .pageText
                ? Self.localPageTextBatchSize
                : Self.localOverlayBatchSize
            requestBatcher = TranslationBatcher(
                maximumItems: min(localMaximum, batcher.maximumItems),
                maximumSourceCharacters: batcher.maximumSourceCharacters
            )
        } else {
            requestBatcher = batcher
        }
        let batches = requestBatcher.makeBatches(
            from: pendingEntries,
            windowRevision: revision,
            copiedSourcePolicy: Self.copiedSourcePolicy(for: snapshot),
            // 只有显式覆盖（划词中文→英文）才把 targetLanguage 写进请求；默认
            // 请求保持 nil，让后端走原本的简体中文 prompt。
            targetLanguage: targetLanguage,
            sourceLanguage: sourceLanguage
        )

        if kind == .deepSeekCloud && batches.count > 1 {
            try await translateBatchesConcurrently(
                batches,
                snapshot: snapshot,
                backend: backend,
                kind: kind,
                model: model,
                effectiveTargetLanguage: effectiveTargetLanguage,
                sourceLanguage: sourceLanguage,
                effectiveCacheScope: effectiveCacheScope,
                revision: revision,
                generation: generation,
                maxConcurrency: 3,
                textByRegionID: &textByRegionID
            )
        } else {
            for batch in batches {
                let result = try await executeBatch(
                    batch,
                    snapshot: snapshot,
                    backend: backend,
                    revision: revision,
                    generation: generation
                )
                try await applyBatchResult(
                    result,
                    for: batch,
                    kind: kind,
                    model: model,
                    effectiveTargetLanguage: effectiveTargetLanguage,
                    sourceLanguage: sourceLanguage,
                    effectiveCacheScope: effectiveCacheScope,
                    revision: revision,
                    generation: generation,
                    textByRegionID: &textByRegionID
                )
            }
        }

        try ensureCurrent(revision: revision, generation: generation)
        try validateCapturePermission(snapshot)
        let rendered: [RenderedTranslation] = plan.orderedRegions.compactMap { region in
            guard let text = textByRegionID[region.id] else { return nil }
            return RenderedTranslation(region: region, text: text)
        }
        let durationMilliseconds = max(0, Int(((clock.now() - startedAt) * 1_000).rounded()))
        let status: EngineMetricStatus = (batches.isEmpty && cacheHitCount > 0) ? .cacheOnly : .success
        let metrics = EngineMetrics(
            inputRegionCount: snapshot.regions.count,
            eligibleRegionCount: plan.eligibleRegionCount,
            cacheHitCount: cacheHitCount,
            batchCount: batches.count,
            translatedRegionCount: rendered.count,
            durationMilliseconds: durationMilliseconds,
            status: status
        )
        setState(.listening)
        emit(.completed(metrics: metrics))
        return EngineOutput(windowRevision: revision, translations: rendered, metrics: metrics)
    }

    /// 滑词 keeps echo-as-failure. Webpage/bridge page text keeps the source
    /// so a copied Ollama response does not retry or open the circuit.
    private static func copiedSourcePolicy(for snapshot: CaptureSnapshot) -> CopiedSourcePolicy {
        guard snapshot.source == .pageText else { return .reject }
        if snapshot.descriptor.bundleIdentifier == "selection.translate" {
            return .reject
        }
        return .keep
    }

    private func executeBatch(
        _ batch: TranslationBatch,
        snapshot: CaptureSnapshot,
        backend: any TranslationBackend,
        revision: UInt64,
        generation: UInt64
    ) async throws -> TranslationResult {
        try ensureCurrent(revision: revision, generation: generation)
        let useCircuitBreaker = snapshot.source != .pageText
        if useCircuitBreaker {
            do {
                try await circuitBreaker.check()
                try ensureCurrent(revision: revision, generation: generation)
            } catch let error as TranslationCoordinatorError {
                if case .circuitOpen = error {
                    setState(.circuitOpen)
                    emit(.failed(status: .circuitOpen))
                } else {
                    await circuitBreaker.cancelProbe()
                }
                throw error
            } catch {
                await circuitBreaker.cancelProbe()
                throw error
            }
        }

        do {
            try validateCapturePermission(snapshot)
            let result = try await backend.translate(batch.request)
            try ensureCurrent(revision: revision, generation: generation)
            try validateCapturePermission(snapshot)
            try validateTranslationResult(result, expectedRequest: batch.request)
            return result
        } catch let error as CaptureError {
            if useCircuitBreaker { await circuitBreaker.cancelProbe() }
            throw error
        } catch let error as TranslationCoordinatorError {
            if useCircuitBreaker { await circuitBreaker.cancelProbe() }
            throw error
        } catch is CancellationError {
            if useCircuitBreaker { await circuitBreaker.cancelProbe() }
            throw CancellationError()
        } catch {
            do {
                try ensureCurrent(revision: revision, generation: generation)
            } catch {
                if useCircuitBreaker { await circuitBreaker.cancelProbe() }
                throw error
            }
            let translationError = error as? TranslationError ?? .networkFailure
            // Page text from the extension is paced by the content script.
            // Recording those timeouts as circuit failures stalled every
            // tab for 30s after three dense-page batches.
            if useCircuitBreaker {
                await circuitBreaker.recordFailure(translationError)
            }
            try ensureCurrent(revision: revision, generation: generation)
            setState(.backendError)
            emit(.failed(status: engineFailureStatus(for: translationError)))
            throw error
        }
    }

    private func translateBatchesConcurrently(
        _ batches: [TranslationBatch],
        snapshot: CaptureSnapshot,
        backend: any TranslationBackend,
        kind: BackendKind,
        model: String,
        effectiveTargetLanguage: String,
        sourceLanguage: TranslationSourceLanguage?,
        effectiveCacheScope: String,
        revision: UInt64,
        generation: UInt64,
        maxConcurrency: Int,
        textByRegionID: inout [UUID: String]
    ) async throws {
        try ensureCurrent(revision: revision, generation: generation)
        let useCircuitBreaker = snapshot.source != .pageText
        if useCircuitBreaker {
            do {
                try await circuitBreaker.check()
                try ensureCurrent(revision: revision, generation: generation)
            } catch let error as TranslationCoordinatorError {
                if case .circuitOpen = error {
                    setState(.circuitOpen)
                    emit(.failed(status: .circuitOpen))
                } else {
                    await circuitBreaker.cancelProbe()
                }
                throw error
            } catch {
                await circuitBreaker.cancelProbe()
                throw error
            }
        }
        do {
            try validateCapturePermission(snapshot)
        } catch {
            if useCircuitBreaker { await circuitBreaker.cancelProbe() }
            throw error
        }

        var nextIndex = 0
        let initialCount = min(maxConcurrency, batches.count)

        do {
            try await withThrowingTaskGroup(of: (TranslationBatch, TranslationResult).self) { group in
                while nextIndex < initialCount {
                    let batch = batches[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let result = try await backend.translate(batch.request)
                        return (batch, result)
                    }
                }

                while let (batch, result) = try await group.next() {
                    try ensureCurrent(revision: revision, generation: generation)
                    try validateCapturePermission(snapshot)
                    try validateTranslationResult(result, expectedRequest: batch.request)
                    try await applyBatchResult(
                        result,
                        for: batch,
                        kind: kind,
                        model: model,
                        effectiveTargetLanguage: effectiveTargetLanguage,
                        sourceLanguage: sourceLanguage,
                        effectiveCacheScope: effectiveCacheScope,
                        revision: revision,
                        generation: generation,
                        textByRegionID: &textByRegionID
                    )
                    if nextIndex < batches.count {
                        let nextBatch = batches[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            let nextResult = try await backend.translate(nextBatch.request)
                            return (nextBatch, nextResult)
                        }
                    }
                }
            }
        } catch let error as CaptureError {
            if useCircuitBreaker { await circuitBreaker.cancelProbe() }
            throw error
        } catch let error as TranslationCoordinatorError {
            if useCircuitBreaker { await circuitBreaker.cancelProbe() }
            throw error
        } catch is CancellationError {
            if useCircuitBreaker { await circuitBreaker.cancelProbe() }
            throw CancellationError()
        } catch {
            do {
                try ensureCurrent(revision: revision, generation: generation)
            } catch {
                if useCircuitBreaker { await circuitBreaker.cancelProbe() }
                throw error
            }
            let translationError = error as? TranslationError ?? .networkFailure
            if useCircuitBreaker {
                await circuitBreaker.recordFailure(translationError)
            }
            try ensureCurrent(revision: revision, generation: generation)
            setState(.backendError)
            emit(.failed(status: engineFailureStatus(for: translationError)))
            throw error
        }
    }

    private func applyBatchResult(
        _ result: TranslationResult,
        for batch: TranslationBatch,
        kind: BackendKind,
        model: String,
        effectiveTargetLanguage: String,
        sourceLanguage: TranslationSourceLanguage?,
        effectiveCacheScope: String,
        revision: UInt64,
        generation: UInt64,
        textByRegionID: inout [UUID: String]
    ) async throws {
        await circuitBreaker.recordSuccess()
        try ensureCurrent(revision: revision, generation: generation)
        let resultByID = Dictionary(uniqueKeysWithValues: result.translations.map { ($0.segmentId, $0.simplifiedChineseText) })
        var cacheBatch: [(key: TranslationCacheKey, value: String)] = []
        cacheBatch.reserveCapacity(batch.entries.count)
        for entry in batch.entries {
            guard let translated = resultByID[entry.item.id] else {
                throw TranslationError.invalidResponse("translation ID is missing")
            }
            let key = TranslationCacheKey(
                source: entry.sourceText,
                backend: kind,
                model: model,
                targetLanguage: effectiveTargetLanguage,
                sourceLanguage: sourceLanguage,
                cacheScope: effectiveCacheScope
            )
            cacheBatch.append((key: key, value: translated))
            for region in entry.regions {
                textByRegionID[region.id] = translated
            }
        }
        await cache.insertBatch(cacheBatch)
        try ensureCurrent(revision: revision, generation: generation)
        emit(.batchCompleted(itemCount: batch.request.items.count))
    }

    private func validateCapturePermission(_ snapshot: CaptureSnapshot) throws {
        do {
            try permissions.snapshot.validateCapture(source: snapshot.source)
        } catch let error as CaptureError {
            if case .protected = error {
                setState(.listening)
            } else {
                setState(.missingPermission)
            }
            emit(.captureBlocked(reason: error, windowRevision: snapshot.descriptor.revision))
            throw error
        }
    }

    private func switchSelection(kind: BackendKind, modelIdentifier: String) async {
        let changed = selectedKind != kind || selectedModelIdentifier != modelIdentifier
        selectedKind = kind
        selectedModelIdentifier = modelIdentifier
        guard changed else { return }
        configurationGeneration &+= 1
        await cancelPendingRequests()
        await cache.removeAll()
        await circuitBreaker.reset()
    }

    private func ensureCurrent(revision: UInt64, generation: UInt64) throws {
        try Task.checkCancellation()
        guard latestRevision == revision,
              revisionGate.latest == revision,
              configurationGeneration == generation else {
            throw TranslationCoordinatorError.staleRevision
        }
    }

    private func setState(_ state: EngineState) {
        _state = state
        emit(.stateChanged(state))
    }

    private func emit(_ event: EngineEvent) {
        eventSink?(event)
    }

}

final class RevisionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    var latest: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func mark(_ revision: UInt64) {
        lock.lock()
        if revision > value {
            value = revision
        }
        lock.unlock()
    }

    func withCurrent(_ revision: UInt64, _ operation: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard value == revision else { return false }
        operation()
        return true
    }
}
