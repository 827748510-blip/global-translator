import Foundation

public actor CoalescingTranslationBackend: TranslationBackend {
    public nonisolated let kind: BackendKind
    public nonisolated let preemptsDifferentKeys: Bool
    public nonisolated let orphanCancellationGrace: Duration
    private let base: any TranslationBackend

    private struct Flight {
        let token: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<[String: String], Error>]
        var orphanCancelTask: Task<Void, Never>?
    }

    // IDs and revisions are remapped for each waiter. Every field that can
    // change translation content or acceptance must stay in the flight key.
    private struct Key: Hashable, Sendable {
        let sources: [String]
        let sourceLanguage: TranslationSourceLanguage?
        let targetLanguage: String?
        let copiedSourcePolicy: String
    }

    private var pending: [Key: Flight] = [:]
    private var completed: (key: Key, values: [String: String])?

    public init(
        base: any TranslationBackend,
        preemptsDifferentKeys: Bool = true,
        orphanCancellationGrace: Duration = .milliseconds(50)
    ) {
        self.base = base
        self.kind = base.kind
        self.preemptsDifferentKeys = preemptsDifferentKeys
        self.orphanCancellationGrace = orphanCancellationGrace
    }

    public nonisolated var underlyingBackend: any TranslationBackend {
        base
    }

    public func healthCheck() async -> BackendHealth { await base.healthCheck() }

    public func lightweightHealthCheck() async -> BackendHealth { await base.lightweightHealthCheck() }

    public func cancelOutstandingRequests() async {
        let flights = Array(pending.values)
        pending.removeAll()
        completed = nil
        for flight in flights {
            flight.orphanCancelTask?.cancel()
            flight.task.cancel()
            for continuation in flight.waiters.values {
                continuation.resume(throwing: CancellationError())
            }
        }
        await base.cancelOutstandingRequests()
    }

    public func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try TranslationRequestValidator.validate(request)
        try Task.checkCancellation()
        let key = Key(
            sources: request.items.map(\.sourceText).sorted(),
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage,
            copiedSourcePolicy: request.copiedSourcePolicy.rawValue
        )
        if let completed, completed.key == key {
            return try remap(completed.values, to: request)
        }
        let waiterID = UUID()
        let values: [String: String] = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                registerWaiter(
                    waiterID: waiterID,
                    key: key,
                    request: request,
                    continuation: continuation
                )
            }
        }, onCancel: {
            Task { await self.cancelWaiter(id: waiterID, key: key) }
        })
        try Task.checkCancellation()
        return try remap(values, to: request)
    }

    private func registerWaiter(
        waiterID: UUID,
        key: Key,
        request: TranslationRequest,
        continuation: CheckedContinuation<[String: String], Error>
    ) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }
        if let completed, completed.key == key {
            continuation.resume(returning: completed.values)
            return
        }
        if var existing = pending[key] {
            existing.orphanCancelTask?.cancel()
            existing.orphanCancelTask = nil
            existing.waiters[waiterID] = continuation
            pending[key] = existing
            return
        }
        if preemptsDifferentKeys {
            let obsolete = Array(pending.values)
            pending.removeAll()
            completed = nil
            for flight in obsolete {
                flight.orphanCancelTask?.cancel()
                flight.task.cancel()
                for waiter in flight.waiters.values {
                    waiter.resume(throwing: CancellationError())
                }
            }
        } else if completed?.key != key {
            completed = nil
        }

        let token = UUID()
        let task = Task<Void, Never> { [weak self, base] in
            let outcome: Result<[String: String], Error>
            do {
                let result = try await base.translate(request)
                try Task.checkCancellation()
                let ids = result.translations.map(\.segmentId)
                guard result.windowRevision == request.windowRevision,
                      ids.count == request.items.count, Set(ids).count == ids.count,
                      Set(ids) == Set(request.items.map(\.id)) else {
                    throw TranslationError.invalidResponse("translation IDs do not match request")
                }
                let sourceByID = Dictionary(uniqueKeysWithValues: request.items.map { ($0.id, $0.sourceText) })
                var values: [String: String] = [:]
                for translation in result.translations {
                    guard let source = sourceByID[translation.segmentId] else { continue }
                    values[source] = translation.simplifiedChineseText
                }
                outcome = .success(values)
            } catch {
                outcome = .failure(error)
            }
            await self?.finishFlight(key: key, token: token, outcome: outcome)
        }
        pending[key] = Flight(
            token: token,
            task: task,
            waiters: [waiterID: continuation],
            orphanCancelTask: nil
        )
    }

    private func cancelWaiter(id waiterID: UUID, key: Key) {
        guard var flight = pending[key],
              let continuation = flight.waiters.removeValue(forKey: waiterID) else {
            return
        }
        // Wake the cancelled caller immediately without waiting for upstream.
        continuation.resume(throwing: CancellationError())
        guard flight.waiters.isEmpty else {
            pending[key] = flight
            return
        }
        if orphanCancellationGrace == .zero {
            flight.orphanCancelTask?.cancel()
            pending.removeValue(forKey: key)
            flight.task.cancel()
            return
        }
        let token = flight.token
        let grace = orphanCancellationGrace
        flight.orphanCancelTask?.cancel()
        flight.orphanCancelTask = Task { [weak self] in
            do {
                try await Task.sleep(for: grace)
            } catch {
                return
            }
            await self?.cancelOrphanFlight(key: key, token: token)
        }
        pending[key] = flight
    }

    private func cancelOrphanFlight(key: Key, token: UUID) {
        guard let flight = pending[key],
              flight.token == token,
              flight.waiters.isEmpty else {
            return
        }
        pending.removeValue(forKey: key)
        flight.task.cancel()
    }

    private func finishFlight(key: Key, token: UUID, outcome: Result<[String: String], Error>) {
        guard let flight = pending[key], flight.token == token else { return }
        flight.orphanCancelTask?.cancel()
        pending.removeValue(forKey: key)
        if case .success(let values) = outcome {
            completed = (key, values)
        }
        for continuation in flight.waiters.values {
            continuation.resume(with: outcome)
        }
    }

    /// Does not cancel in-flight translates. Overlay/bridge coalescers must
    /// not drop a live translation when 滑词 优化提示词 uses the same serial slot.
    public func completePlain(system: String, user: String) async throws -> String {
        try await completePlain(system: system, user: user, options: .default)
    }

    public func completePlain(system: String, user: String, options: PlainCompletionOptions) async throws -> String {
        try Task.checkCancellation()
        return try await base.completePlain(system: system, user: user, options: options)
    }

    public func streamPlain(
        system: String,
        user: String,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        try await streamPlain(system: system, user: user, options: .default, onDelta: onDelta)
    }

    public func streamPlain(
        system: String,
        user: String,
        options: PlainCompletionOptions,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        return try await base.streamPlain(system: system, user: user, options: options, onDelta: onDelta)
    }

    private func remap(_ values: [String: String], to request: TranslationRequest) throws -> TranslationResult {
        let translations = try request.items.map { item in
            guard let text = values[item.sourceText] else { throw TranslationError.invalidResponse("translation is missing") }
            return Translation(segmentId: item.id, simplifiedChineseText: text)
        }
        return TranslationResult(windowRevision: request.windowRevision, translations: translations)
    }
}
