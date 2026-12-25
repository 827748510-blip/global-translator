import Foundation
import GlobalTranslatorCapture
import GlobalTranslatorCore
import Network
import os

public enum ExtensionBridgeError: Error, Equatable, Sendable {
    /// Automatic translation is switched off in the menu bar app.
    case translatorInactive
    /// No configured session/coordinator is available to serve the request.
    case translatorUnavailable
}

/// Aligned with the request `texts` array. Filtered items (already Chinese,
/// URLs, identifiers) return their original text unchanged. Indexes in
/// `retryIndexes` (`translations` entry `nil`) were transient backend failures
/// and must not be treated as "already asked".
public struct ExtensionBridgeTranslation: Equatable, Sendable {
    public let translations: [String?]
    public let retryIndexes: [Int]

    public init(translations: [String?], retryIndexes: [Int] = []) {
        self.translations = translations
        self.retryIndexes = retryIndexes
    }
}

/// Loopback-only HTTP endpoint used by the "Global Translator Bridge"
/// browser extension. The extension pins its own key, so its extension ID —
/// and therefore its `Origin` header — is stable; requests carrying any
/// other origin (e.g. a website probing localhost) are rejected, and the
/// listener never leaves the loopback interface.
///
/// Protocol:
///   GET  /health           -> 200 {"ok":true,"videoTranslateEnabled":Bool,"autoTranslateEnabled":Bool,"backendReady":Bool,"videoAsrStatus":String,"cacheRevision":Int}
///   POST /translate        {"texts":[String],"sourceLanguage"?:String,"pageOrigin"?:String} -> 200
///                           {"translations":[String?], "retry":[Int]}
///                           filtered items echo source text; `null` + `retry`
///                           lists indexes that failed transiently and should
///                           be asked again.
///   POST /video-translate  {"enabled":Bool} -> 200 {"ok":true,"videoTranslateEnabled":Bool}
///                           Requires desktop automatic translation to be active.
///   POST /video-asr        {"needed"?:Bool} -> 200 VideoASRSnapshot JSON
///                           English ASR cues for the extension to POST /translate.
///                           Audio never appears in this payload.
///   OPTIONS *              -> 204 with CORS headers for the extension origin.
public final class ExtensionBridgeServer: @unchecked Sendable {
    public typealias TranslateHandler = @MainActor @Sendable ([String]) async throws -> ExtensionBridgeTranslation
    public typealias ContextualTranslateHandler = @MainActor @Sendable ([String], TranslationSourceLanguage?) async throws -> ExtensionBridgeTranslation
    public typealias ScopedTranslateHandler = @MainActor @Sendable ([String], TranslationSourceLanguage?, String?) async throws -> ExtensionBridgeTranslation
    public typealias VideoTranslateEnabledHandler = @MainActor @Sendable () -> Bool
    public typealias SetVideoTranslateEnabledHandler = @MainActor @Sendable (Bool) -> Bool
    public typealias AutoTranslateEnabledHandler = @MainActor @Sendable () -> Bool
    public typealias BackendReadyHandler = @MainActor @Sendable () -> Bool
    public typealias BlockedReasonHandler = @MainActor @Sendable () -> String?
    public typealias VideoASRSnapshotHandler = @MainActor @Sendable () -> VideoASRSnapshot
    public typealias VideoASRNeededHandler = @MainActor @Sendable (Bool) -> Void
    public typealias CacheRevisionHandler = @MainActor @Sendable () -> Int
    public typealias StartFailureHandler = @MainActor @Sendable (String) -> Void

    /// Origin produced by the extension whose manifest pins the bundled key.
    /// The ID is what Chrome actually derives from the manifest key —
    /// verified stable across install paths. Re-verified 2026-09-08 against
    /// Chrome for Testing 151 with a fresh profile loading `extension/`:
    /// the live isolated-world origin is `fjggaipmhcfmgikhkjppkdliaoopaefc`.
    public static let allowedOrigin = "chrome-extension://fjggaipmhcfmgikhkjppkdliaoopaefc"
    /// Exactly one accepted origin: the shipped extension. The legacy sideload
    /// ID is deliberately not whitelisted any more.
    public static let allowedOrigins: Set<String> = [allowedOrigin]
    public static let defaultPort: UInt16 = 9_233

    private static let maximumHeaderBytes = 16_384
    private static let maximumBodyBytes = 2_000_000
    private static let maximumTexts = 400
    private static let maximumTextUTF8 = 4_000
    static let maximumTotalCharacters = 32_000
    static let maximumRequestsPerConnection = 100
    private static let maximumConcurrentConnections = 32
    private static let maximumConcurrentTranslateTasks = 8
    private static let readTimeoutSeconds: TimeInterval = 5
    private static let keepAliveTimeoutSeconds: TimeInterval = 30
    private static let translateTimeoutSeconds: TimeInterval = 180
    private static let headerDelimiter = Data("\r\n\r\n".utf8)
    private static let owsCharacters = CharacterSet(charactersIn: " \t")

    private struct BridgeTranslateTimeoutError: Error, Sendable {}

    private enum TranslateSlotReservation: Sendable {
        case connectionClosed
        case concurrencyLimited
        case reserved(timeoutSeconds: TimeInterval)
    }

    private struct ConnectionState: @unchecked Sendable {
        var listener: NWListener?
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var readTimers: [ObjectIdentifier: Task<Void, Never>] = [:]
        var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        var activeTaskTokens: [ObjectIdentifier: UUID] = [:]
        var requestCounts: [ObjectIdentifier: Int] = [:]
        var activeTranslateCount = 0
        var translateTimeoutSeconds: TimeInterval = ExtensionBridgeServer.translateTimeoutSeconds
        var maxRequestsPerConnection: Int = ExtensionBridgeServer.maximumRequestsPerConnection
        var preflightRateLimiter = BridgeRateLimiter(capacity: 60, refillPerSecond: 20)
        var boundPort: UInt16?
    }

    private let requestedPort: UInt16
    private let logger: (any AppRuntimeLogger)?
    private let videoTranslateEnabled: VideoTranslateEnabledHandler
    private let setVideoTranslateEnabled: SetVideoTranslateEnabledHandler
    private let autoTranslateEnabled: AutoTranslateEnabledHandler
    private let backendReady: BackendReadyHandler
    private let blockedReason: BlockedReasonHandler
    private let videoASRSnapshot: VideoASRSnapshotHandler
    private let videoASRSetNeeded: VideoASRNeededHandler
    private let cacheRevision: CacheRevisionHandler
    private let onStartFailure: StartFailureHandler?
    private let handler: ScopedTranslateHandler
    private let queue = DispatchQueue(label: "global-translator.extension-bridge")
    private let stateLock = OSAllocatedUnfairLock(initialState: ConnectionState())
    /// Token bucket: burst 30, refilled at 10/s. Cost is weighted by both item
    /// count and total characters so a burst of large requests cannot drain the
    /// user's translation quota.
    private let rateLimiter = BridgeRateLimiter(capacity: 30, refillPerSecond: 10)
    private let controlRateLimiter = BridgeRateLimiter(capacity: 20, refillPerSecond: 5)

    /// Actual bound port; populated once the listener reports `.ready`
    /// (mainly so tests can bind port 0).
    public var boundPort: UInt16? {
        stateLock.withLock { $0.boundPort }
    }

    var isListening: Bool {
        stateLock.withLock { $0.listener != nil }
    }

    var trackedConnectionCount: Int {
        stateLock.withLock { $0.connections.count }
    }

    var activeTranslateTaskCount: Int {
        stateLock.withLock { $0.activeTasks.count }
    }

    var activeTranslateCount: Int {
        stateLock.withLock { $0.activeTranslateCount }
    }

    func setTranslateTimeoutForTesting(_ seconds: TimeInterval) {
        stateLock.withLock { $0.translateTimeoutSeconds = seconds }
    }

    func setMaxRequestsPerConnectionForTesting(_ limit: Int) {
        stateLock.withLock { $0.maxRequestsPerConnection = max(1, limit) }
    }

    func setPreflightRateLimiterForTesting(capacity: Double, refillPerSecond: Double) {
        stateLock.withLock {
            $0.preflightRateLimiter = BridgeRateLimiter(capacity: capacity, refillPerSecond: refillPerSecond)
        }
    }

    public init(
        port: UInt16 = ExtensionBridgeServer.defaultPort,
        logger: (any AppRuntimeLogger)? = nil,
        videoTranslateEnabled: @escaping VideoTranslateEnabledHandler = { false },
        setVideoTranslateEnabled: @escaping SetVideoTranslateEnabledHandler = { $0 },
        autoTranslateEnabled: @escaping AutoTranslateEnabledHandler = { true },
        backendReady: @escaping BackendReadyHandler = { true },
        blockedReason: @escaping BlockedReasonHandler = { nil },
        videoASRSnapshot: @escaping VideoASRSnapshotHandler = { .idle },
        videoASRSetNeeded: @escaping VideoASRNeededHandler = { _ in },
        cacheRevision: @escaping CacheRevisionHandler = { 0 },
        onStartFailure: StartFailureHandler? = nil,
        scopedHandler: @escaping ScopedTranslateHandler
    ) {
        self.requestedPort = port
        self.logger = logger
        self.videoTranslateEnabled = videoTranslateEnabled
        self.setVideoTranslateEnabled = setVideoTranslateEnabled
        self.autoTranslateEnabled = autoTranslateEnabled
        self.backendReady = backendReady
        self.blockedReason = blockedReason
        self.videoASRSnapshot = videoASRSnapshot
        self.videoASRSetNeeded = videoASRSetNeeded
        self.cacheRevision = cacheRevision
        self.onStartFailure = onStartFailure
        self.handler = scopedHandler
    }

    public convenience init(
        port: UInt16 = ExtensionBridgeServer.defaultPort,
        logger: (any AppRuntimeLogger)? = nil,
        videoTranslateEnabled: @escaping VideoTranslateEnabledHandler = { false },
        setVideoTranslateEnabled: @escaping SetVideoTranslateEnabledHandler = { $0 },
        autoTranslateEnabled: @escaping AutoTranslateEnabledHandler = { true },
        backendReady: @escaping BackendReadyHandler = { true },
        blockedReason: @escaping BlockedReasonHandler = { nil },
        videoASRSnapshot: @escaping VideoASRSnapshotHandler = { .idle },
        videoASRSetNeeded: @escaping VideoASRNeededHandler = { _ in },
        cacheRevision: @escaping CacheRevisionHandler = { 0 },
        onStartFailure: StartFailureHandler? = nil,
        handler: @escaping ContextualTranslateHandler
    ) {
        self.init(
            port: port,
            logger: logger,
            videoTranslateEnabled: videoTranslateEnabled,
            setVideoTranslateEnabled: setVideoTranslateEnabled,
            autoTranslateEnabled: autoTranslateEnabled,
            backendReady: backendReady,
            blockedReason: blockedReason,
            videoASRSnapshot: videoASRSnapshot,
            videoASRSetNeeded: videoASRSetNeeded,
            cacheRevision: cacheRevision,
            onStartFailure: onStartFailure,
            scopedHandler: { texts, language, _ in
                try await handler(texts, language)
            }
        )
    }

    /// Preserve callers of the original texts-only Swift API as well as the
    /// original HTTP payload. The application uses the contextual overload.
    public convenience init(
        port: UInt16 = ExtensionBridgeServer.defaultPort,
        logger: (any AppRuntimeLogger)? = nil,
        videoTranslateEnabled: @escaping VideoTranslateEnabledHandler = { false },
        videoASRSnapshot: @escaping VideoASRSnapshotHandler = { .idle },
        videoASRSetNeeded: @escaping VideoASRNeededHandler = { _ in },
        cacheRevision: @escaping CacheRevisionHandler = { 0 },
        onStartFailure: StartFailureHandler? = nil,
        handler: @escaping TranslateHandler
    ) {
        self.init(
            port: port,
            logger: logger,
            videoTranslateEnabled: videoTranslateEnabled,
            videoASRSnapshot: videoASRSnapshot,
            videoASRSetNeeded: videoASRSetNeeded,
            cacheRevision: cacheRevision,
            onStartFailure: onStartFailure,
            scopedHandler: { texts, _, _ in try await handler(texts) }
        )
    }

    public func start() {
        let alreadyStarted = stateLock.withLock { $0.listener != nil }
        guard !alreadyStarted else { return }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        do {
            let newListener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: requestedPort) ?? .any)
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self, let activeListener = newListener else { return }
                switch state {
                case .ready:
                    let actualPort = activeListener.port?.rawValue
                    self.stateLock.withLock { current in
                        guard current.listener === activeListener else { return }
                        current.boundPort = actualPort
                    }
                    self.logger?.event("bridge_listening", fields: [
                        "port": String(actualPort ?? 0)
                    ])
                case .failed(let error):
                    let token = Self.listenerFailureToken(error)
                    let message = Self.listenerFailureMessage(error, port: self.requestedPort)
                    let cancelled = self.stateLock.withLock { current -> NWListener? in
                        guard current.listener === activeListener else { return nil }
                        current.listener = nil
                        current.boundPort = nil
                        return activeListener
                    }
                    guard let cancelled else { return }
                    cancelled.cancel()
                    self.logger?.event("bridge_failed", fields: ["status": token])
                    if let onStartFailure = self.onStartFailure {
                        Task { @MainActor in
                            onStartFailure(message)
                        }
                    }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            let installed = stateLock.withLock { current -> Bool in
                guard current.listener == nil else { return false }
                current.listener = newListener
                return true
            }
            guard installed else {
                newListener.cancel()
                return
            }
            newListener.start(queue: queue)
        } catch {
            let token = Self.listenerFailureToken(error)
            let message = Self.listenerFailureMessage(error, port: requestedPort)
            logger?.event("bridge_failed", fields: ["status": token])
            if let onStartFailure {
                Task { @MainActor in
                    onStartFailure(message)
                }
            }
        }
    }

    public func stop() {
        let teardown = stateLock.withLock { current -> (NWListener?, [NWConnection], [Task<Void, Never>], [Task<Void, Never>]) in
            let activeListener = current.listener
            current.listener = nil
            current.boundPort = nil
            let conns = Array(current.connections.values)
            let timers = Array(current.readTimers.values)
            let tasks = Array(current.activeTasks.values)
            current.connections.removeAll()
            current.readTimers.removeAll()
            current.activeTasks.removeAll()
            current.activeTaskTokens.removeAll()
            current.requestCounts.removeAll()
            return (activeListener, conns, timers, tasks)
        }
        teardown.0?.cancel()
        teardown.2.forEach { $0.cancel() }
        teardown.3.forEach { $0.cancel() }
        teardown.1.forEach { $0.cancel() }
    }

    // MARK: - Connection plumbing

    private func handle(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let accepted = stateLock.withLock { current -> Bool in
            guard current.connections.count < Self.maximumConcurrentConnections else { return false }
            current.connections[id] = connection
            current.requestCounts[id] = 0
            return true
        }
        guard accepted else {
            logger?.event("bridge_rejected", fields: ["status": "connection_limit"])
            connection.cancel()
            return
        }

        let timeoutTask = armReadTimer(for: id, connection: connection, timeout: Self.readTimeoutSeconds)
        _ = timeoutTask

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.cleanupConnection(id: id)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(on: connection, id: id, buffer: Data(), head: nil)
    }

    @discardableResult
    private func armReadTimer(
        for id: ObjectIdentifier,
        connection: NWConnection,
        timeout: TimeInterval
    ) -> Task<Void, Never> {
        let timeoutTask = Task { [weak self, weak connection] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self, let connection else { return }
            self.cleanupConnection(id: id)
            self.logger?.event("bridge_rejected", fields: ["status": "read_timeout"])
            connection.cancel()
        }
        let previous = stateLock.withLock { current -> Task<Void, Never>? in
            guard current.connections[id] != nil else { return nil }
            let old = current.readTimers[id]
            current.readTimers[id] = timeoutTask
            return old
        }
        previous?.cancel()
        return timeoutTask
    }

    private func isConnectionTracked(id: ObjectIdentifier) -> Bool {
        stateLock.withLock { $0.connections[id] != nil }
    }

    private func cleanupConnection(id: ObjectIdentifier) {
        let (timer, task) = stateLock.withLock { current -> (Task<Void, Never>?, Task<Void, Never>?) in
            current.connections.removeValue(forKey: id)
            let t = current.readTimers.removeValue(forKey: id)
            current.activeTaskTokens.removeValue(forKey: id)
            current.requestCounts.removeValue(forKey: id)
            let active = current.activeTasks.removeValue(forKey: id)
            return (t, active)
        }
        timer?.cancel()
        task?.cancel()
    }

    private func clearReadTimer(for id: ObjectIdentifier) {
        let timer = stateLock.withLock { $0.readTimers.removeValue(forKey: id) }
        timer?.cancel()
    }

    private func receive(on connection: NWConnection, id: ObjectIdentifier, buffer: Data, head: ParsedHead?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let content { buffer.append(content) }
            self.processBufferedInput(on: connection, id: id, buffer: buffer, head: head, isComplete: isComplete, error: error)
        }
    }

    private func processBufferedInput(
        on connection: NWConnection,
        id: ObjectIdentifier,
        buffer: Data,
        head: ParsedHead?,
        isComplete: Bool,
        error: NWError?
    ) {
        if buffer.count > Self.maximumBodyBytes + Self.maximumHeaderBytes {
            clearReadTimer(for: id)
            send(.error(status: 413, message: "payload too large", code: "payload_too_large", cors: false), on: connection, id: id)
            return
        }
        var activeHead = head
        if activeHead == nil {
            switch Self.parseHead(buffer) {
            case .incomplete:
                if isComplete || error != nil {
                    cleanupConnection(id: id)
                    connection.cancel()
                } else {
                    receive(on: connection, id: id, buffer: buffer, head: nil)
                }
                return
            case .malformed(let status, let message, let code):
                clearReadTimer(for: id)
                send(.error(status: status, message: message, code: code, cors: false), on: connection, id: id)
                return
            case .complete(let parsed):
                guard isAllowedHost(parsed.host) else {
                    clearReadTimer(for: id)
                    logger?.event("bridge_rejected", fields: ["status": "host", "path": parsed.path])
                    send(.error(status: 403, message: "forbidden", code: "invalid_host"), on: connection, id: id)
                    return
                }
                if parsed.method != "OPTIONS" && !Self.allowedOrigins.contains(parsed.origin ?? "") {
                    clearReadTimer(for: id)
                    logger?.event("bridge_rejected", fields: ["status": "origin", "path": parsed.path])
                    send(.error(status: 403, message: "forbidden", code: "invalid_origin"), on: connection, id: id)
                    return
                }
                activeHead = parsed
            }
        }
        guard let parsedHead = activeHead else { return }
        let bodyEnd = parsedHead.bodyStart + parsedHead.contentLength
        if buffer.count >= bodyEnd {
            clearReadTimer(for: id)
            let body = buffer.subdata(in: parsedHead.bodyStart..<bodyEnd)
            let trailing = buffer.count > bodyEnd ? Data(buffer[bodyEnd...]) : Data()
            let (requestCount, maxRequests) = stateLock.withLock { current -> (Int, Int) in
                let next = (current.requestCounts[id] ?? 0) + 1
                current.requestCounts[id] = next
                return (next, current.maxRequestsPerConnection)
            }
            let effectiveKeepAlive = parsedHead.keepAlive && requestCount < maxRequests
            let request = Request(
                method: parsedHead.method,
                path: parsedHead.path,
                origin: parsedHead.origin,
                body: body,
                keepAlive: effectiveKeepAlive,
                trailingBuffer: effectiveKeepAlive ? trailing : Data()
            )
            dispatch(request, on: connection, id: id)
        } else if isComplete || error != nil {
            cleanupConnection(id: id)
            connection.cancel()
        } else {
            receive(on: connection, id: id, buffer: buffer, head: parsedHead)
        }
    }

    private func scheduleNextKeepAliveRequest(on connection: NWConnection, id: ObjectIdentifier, buffer: Data) {
        guard isConnectionTracked(id: id) else {
            connection.cancel()
            return
        }
        armReadTimer(for: id, connection: connection, timeout: Self.keepAliveTimeoutSeconds)
        if buffer.isEmpty {
            receive(on: connection, id: id, buffer: Data(), head: nil)
        } else {
            processBufferedInput(on: connection, id: id, buffer: buffer, head: nil, isComplete: false, error: nil)
        }
    }

    private struct ParsedHead {
        let method: String
        let path: String
        let origin: String?
        let host: String?
        let contentLength: Int
        let bodyStart: Int
        let keepAlive: Bool
    }

    private enum HeadParseResult {
        case incomplete
        case malformed(Int, String, String)
        case complete(ParsedHead)
    }

    private struct Request {
        let method: String
        let path: String
        let origin: String?
        let body: Data
        let keepAlive: Bool
        let trailingBuffer: Data
    }

    private static func isValidHeaderName(_ name: Substring) -> Bool {
        guard !name.isEmpty else { return false }
        for scalar in name.unicodeScalars {
            let v = scalar.value
            // RFC 9110 §5.6.2 token characters (tchar): excludes SP, HTAB, CTLs, NUL, and delimiters.
            let isAlpha = (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
            let isDigit = (v >= 0x30 && v <= 0x39)
            let isSymbol = v == 0x21 || v == 0x23 || v == 0x24 || v == 0x25 || v == 0x26
                || v == 0x27 || v == 0x2A || v == 0x2B || v == 0x2D || v == 0x2E
                || v == 0x5E || v == 0x5F || v == 0x60 || v == 0x7C || v == 0x7E
            guard isAlpha || isDigit || isSymbol else {
                return false
            }
        }
        return true
    }

    private static func isValidHeaderValue(_ value: Substring) -> Bool {
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v == 0x09 { continue } // HTAB allowed in RFC 9110 §5.5 field-value
            guard v >= 0x20 && v != 0x7F else {
                return false
            }
        }
        return true
    }

    private static func isValidRequestTarget(_ target: Substring) -> Bool {
        guard !target.isEmpty, target.first == "/" || target == "*" else {
            return false
        }
        return target.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    private static func parseHead(_ buffer: Data) -> HeadParseResult {
        let scanEnd = min(buffer.count, maximumHeaderBytes + 4)
        guard let headerRange = buffer[..<scanEnd].range(of: Self.headerDelimiter) else {
            return buffer.count > maximumHeaderBytes
                ? .malformed(431, "request header fields too large", "header_too_large")
                : .incomplete
        }
        guard headerRange.lowerBound <= maximumHeaderBytes else {
            return .malformed(431, "request header fields too large", "header_too_large")
        }
        let headerData = buffer[buffer.startIndex..<headerRange.lowerBound]
        if headerData.contains(0x00) {
            return .malformed(400, "bad request", "bad_request")
        }
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .malformed(400, "bad request", "bad_request")
        }
        var lines = headerText.components(separatedBy: "\r\n")
        guard !lines.isEmpty else {
            return .malformed(400, "bad request", "bad_request")
        }
        for line in lines {
            if line.contains("\r") || line.contains("\n") {
                return .malformed(400, "bad request", "bad_request")
            }
        }
        let requestLine = lines.removeFirst()
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3,
              !parts[0].isEmpty,
              parts[0].allSatisfy({ $0.isASCII && $0.isLetter }),
              isValidRequestTarget(parts[1]),
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else {
            return .malformed(400, "bad request", "bad_request")
        }
        let httpVersion = String(parts[2])
        var origin: String?
        var seenOrigin = false
        var host: String?
        var seenHost = false
        var contentLength: Int?
        var connectionClose = false
        var connectionKeepAlive = false
        for line in lines {
            guard !line.isEmpty,
                  let separator = line.firstIndex(of: ":") else {
                return .malformed(400, "bad request", "bad_request")
            }
            let rawName = line[..<separator]
            // RFC 9112 §5.1: no whitespace between header field-name and colon, and token characters only.
            guard isValidHeaderName(rawName) else {
                return .malformed(400, "bad request", "bad_request")
            }
            let rawValue = line[line.index(after: separator)...]
            guard isValidHeaderValue(rawValue) else {
                return .malformed(400, "bad request", "bad_request")
            }
            let name = rawName.lowercased()
            let value = rawValue.trimmingCharacters(in: Self.owsCharacters)
            switch name {
            case "origin":
                guard !seenOrigin else { return .malformed(400, "duplicate origin", "duplicate_origin") }
                seenOrigin = true
                origin = value
            case "host":
                guard !seenHost else { return .malformed(400, "duplicate host", "duplicate_host") }
                seenHost = true
                host = value
            case "connection":
                for rawToken in value.split(separator: ",") {
                    let token = rawToken.trimmingCharacters(in: Self.owsCharacters).lowercased()
                    if token == "close" { connectionClose = true }
                    if token == "keep-alive" { connectionKeepAlive = true }
                }
            case "transfer-encoding":
                return .malformed(400, "transfer-encoding unsupported", "transfer_encoding_unsupported")
            case "content-length":
                guard contentLength == nil,
                      !value.isEmpty,
                      value.allSatisfy(\.isASCII),
                      value.allSatisfy(\.isNumber),
                      let parsed = Int(value),
                      parsed >= 0 else {
                    return .malformed(400, "invalid content-length", "invalid_content_length")
                }
                guard parsed <= maximumBodyBytes else {
                    return .malformed(413, "payload too large", "payload_too_large")
                }
                contentLength = parsed
            default:
                break
            }
        }
        let keepAlive = httpVersion == "HTTP/1.1"
            ? !connectionClose
            : (connectionKeepAlive && !connectionClose)
        return .complete(ParsedHead(
            method: String(parts[0]).uppercased(),
            path: String(parts[1]),
            origin: origin,
            host: host,
            contentLength: contentLength ?? 0,
            bodyStart: headerRange.upperBound,
            keepAlive: keepAlive
        ))
    }

    private func isAllowedHost(_ rawHost: String?) -> Bool {
        guard let rawHost, !rawHost.isEmpty else {
            return false
        }
        let raw = rawHost.lowercased()
        guard raw == raw.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        let expectedPort = stateLock.withLock { $0.boundPort } ?? (requestedPort > 0 ? requestedPort : nil)
        if raw.hasPrefix("[") {
            guard let close = raw.firstIndex(of: "]") else { return false }
            let bracketedHost = String(raw[raw.index(after: raw.startIndex)..<close])
            guard bracketedHost == "::1" else { return false }
            let rest = raw[raw.index(after: close)...]
            if rest.isEmpty { return expectedPort == nil }
            guard rest.hasPrefix(":") else { return false }
            let portPart = rest.dropFirst()
            guard !portPart.isEmpty,
                  portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = UInt16(portPart) else { return false }
            return expectedPort == nil || port == expectedPort
        }
        if let colon = raw.firstIndex(of: ":") {
            let hostPart = String(raw[..<colon])
            let portPart = raw[raw.index(after: colon)...]
            guard ["127.0.0.1", "localhost"].contains(hostPart),
                  !portPart.isEmpty,
                  portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = UInt16(portPart) else { return false }
            return expectedPort == nil || port == expectedPort
        }
        // Once bound to a concrete non-zero port, require an explicit matching port in Host.
        guard expectedPort == nil else { return false }
        return ["127.0.0.1", "localhost"].contains(raw)
    }

    static func translateRateLimitCost(textCount: Int, totalCharacters: Int) -> Double {
        let countCost = 1.0 + floor(Double(max(0, textCount - 1)) / 15.0)
        let charCost = 1.0 + floor(Double(max(0, totalCharacters - 1)) / 1_500.0)
        return min(30.0, max(countCost, charCost))
    }

    private static func listenerFailureToken(_ error: Error) -> String {
        if let nwError = error as? NWError {
            switch nwError {
            case .posix(let code):
                switch code {
                case .EADDRINUSE: return "address_in_use"
                case .EACCES, .EPERM: return "permission_denied"
                case .EADDRNOTAVAIL: return "address_unavailable"
                default: return "posix_error"
                }
            case .dns:
                return "dns_error"
            case .tls:
                return "tls_error"
            default:
                return "listener_failed"
            }
        }
        return "listener_failed"
    }

    private static func listenerFailureMessage(_ error: Error, port: UInt16) -> String {
        switch listenerFailureToken(error) {
        case "address_in_use":
            return "本地扩展桥端口 \(port) 已被占用，浏览器扩展将无法连接"
        case "permission_denied":
            return "本地扩展桥端口 \(port) 绑定被系统拒绝"
        default:
            return "本地扩展桥服务启动失败（端口 \(port)）"
        }
    }

    private static func translateFailureToken(_ error: Error) -> String {
        if error is BridgeTranslateTimeoutError {
            return "timeout"
        }
        if let bridgeError = error as? ExtensionBridgeError {
            switch bridgeError {
            case .translatorInactive: return "translator_inactive"
            case .translatorUnavailable: return "translator_unavailable"
            }
        }
        if error is CaptureError {
            return "capture_blocked"
        }
        if let translationError = error as? TranslationError {
            switch translationError {
            case .invalidRequest: return "invalid_request"
            case .missingCredential: return "missing_credential"
            case .unauthorized: return "unauthorized"
            case .forbidden: return "forbidden"
            case .rateLimited: return "rate_limited"
            case .serverFailure: return "server_failure"
            case .timeout: return "backend_timeout"
            case .networkFailure: return "network_failure"
            case .redirectRejected: return "redirect_rejected"
            case .modelUnavailable: return "model_unavailable"
            case .invalidConfiguration: return "invalid_configuration"
            case .invalidResponse: return "invalid_response"
            }
        }
        return "translation_failed"
    }

    // MARK: - Routing

    private func dispatch(_ request: Request, on connection: NWConnection, id: ObjectIdentifier) {
        guard !request.method.isEmpty else {
            send(.error(status: 400, message: "bad request", code: "bad_request", cors: false), on: connection, id: id)
            return
        }
        if request.method == "OPTIONS" {
            let preflightLimiter = stateLock.withLock { $0.preflightRateLimiter }
            guard preflightLimiter.allow() else {
                logger?.event("bridge_rejected", fields: ["status": "preflight_rate_limited"])
                send(.error(status: 429, message: "too many requests", code: "rate_limited", cors: false), on: connection, id: id)
                return
            }
            let preflight = corsPreflightResponse(for: request.origin)
            let keepAlive = preflight.status == 204 ? request.keepAlive : false
            send(
                preflight,
                on: connection,
                id: id,
                keepAlive: keepAlive,
                trailingBuffer: keepAlive ? request.trailingBuffer : Data()
            )
            return
        }
        guard Self.allowedOrigins.contains(request.origin ?? "") else {
            logger?.event("bridge_rejected", fields: ["status": "origin", "path": request.path])
            send(.error(status: 403, message: "forbidden", code: "invalid_origin"), on: connection, id: id)
            return
        }
        switch (request.method, request.path) {
        // POST as well as GET: browsers omit the Origin header on plain GET
        // fetches, so the extension pings with POST to prove its identity.
        case ("GET", "/health"), ("POST", "/health"):
            guard controlRateLimiter.allow() else {
                send(.error(status: 429, message: "too many requests", code: "rate_limited"), on: connection, id: id, origin: request.origin)
                return
            }
            Task { [weak self] in
                guard let self else { return }
                let (videoOn, autoOn, ready, reason, asr, revision) = await MainActor.run {
                    (
                        self.videoTranslateEnabled(),
                        self.autoTranslateEnabled(),
                        self.backendReady(),
                        self.blockedReason(),
                        self.videoASRSnapshot(),
                        self.cacheRevision()
                    )
                }
                self.queue.async {
                    var object: [String: Any] = [
                        "ok": true,
                        "videoTranslateEnabled": videoOn,
                        "autoTranslateEnabled": autoOn,
                        "backendReady": ready,
                        "videoAsrStatus": asr.status.rawValue,
                        "cacheRevision": revision
                    ]
                    if let reason, !reason.isEmpty {
                        object["blockedReason"] = reason
                    }
                    self.send(
                        .json(status: 200, object: object),
                        on: connection,
                        id: id,
                        origin: request.origin,
                        keepAlive: request.keepAlive,
                        trailingBuffer: request.trailingBuffer
                    )
                }
            }
        case ("POST", "/video-translate"):
            handleSetVideoTranslate(request, on: connection, id: id)
        case ("POST", "/translate"):
            handleTranslate(request.body, origin: request.origin, on: connection, id: id)
        case ("POST", "/video-asr"):
            handleVideoASR(request, on: connection, id: id)
        default:
            send(
                .error(status: 404, message: "not found", code: "not_found"),
                on: connection,
                id: id,
                origin: request.origin,
                keepAlive: request.keepAlive,
                trailingBuffer: request.trailingBuffer
            )
        }
    }

    private func handleSetVideoTranslate(_ request: Request, on connection: NWConnection, id: ObjectIdentifier) {
        let origin = request.origin
        guard controlRateLimiter.allow() else {
            send(.error(status: 429, message: "too many requests", code: "rate_limited"), on: connection, id: id, origin: origin)
            return
        }
        guard let payload = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let enabled = payload["enabled"] as? Bool else {
            send(.error(status: 400, message: "bad request", code: "invalid_payload"), on: connection, id: id, origin: origin)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let resolved: Bool? = await MainActor.run {
                if enabled && !self.autoTranslateEnabled() {
                    return nil
                }
                return self.setVideoTranslateEnabled(enabled)
            }
            self.queue.async {
                guard let resolved else {
                    self.send(
                        .error(status: 503, message: "inactive", code: "translator_inactive"),
                        on: connection,
                        id: id,
                        origin: origin,
                        keepAlive: request.keepAlive,
                        trailingBuffer: request.trailingBuffer
                    )
                    return
                }
                self.send(
                    .json(status: 200, object: [
                        "ok": true,
                        "videoTranslateEnabled": resolved
                    ]),
                    on: connection,
                    id: id,
                    origin: origin,
                    keepAlive: request.keepAlive,
                    trailingBuffer: request.trailingBuffer
                )
            }
        }
    }

    private func handleTranslate(_ body: Data, origin: String?, on connection: NWConnection, id: ObjectIdentifier) {
        guard let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let texts = payload["texts"] as? [String],
              !texts.isEmpty, texts.count <= Self.maximumTexts,
              texts.allSatisfy({ $0.utf8.count <= Self.maximumTextUTF8 }) else {
            send(.error(status: 400, message: "bad request", code: "invalid_payload"), on: connection, id: id, origin: origin)
            return
        }
        let totalCharacters = texts.reduce(0) { $0 + $1.count }
        guard totalCharacters <= Self.maximumTotalCharacters else {
            send(.error(status: 413, message: "payload too large", code: "payload_too_large"), on: connection, id: id, origin: origin)
            return
        }
        // Missing hints retain the legacy protocol. Present hints must be
        // bounded tags, including their JSON type; null/objects are invalid.
        var sourceLanguage: TranslationSourceLanguage?
        if let raw = payload["sourceLanguage"] {
            guard let tag = raw as? String, let language = TranslationSourceLanguage(tag) else {
                send(.error(status: 400, message: "bad request", code: "invalid_payload"), on: connection, id: id, origin: origin)
                return
            }
            sourceLanguage = language
        }
        var validatedPageOrigin: String?
        if let rawOrigin = payload["pageOrigin"] {
            guard let parsed = Self.normalizedPageOrigin(rawOrigin) else {
                send(.error(status: 400, message: "bad request", code: "invalid_payload"), on: connection, id: id, origin: origin)
                return
            }
            validatedPageOrigin = parsed
        }
        let cost = Self.translateRateLimitCost(textCount: texts.count, totalCharacters: totalCharacters)
        guard rateLimiter.allow(cost: cost) else {
            logger?.event("bridge_translate", fields: ["status": "rate_limited"])
            send(.error(status: 429, message: "too many requests", code: "rate_limited"), on: connection, id: id, origin: origin)
            return
        }
        let token = UUID()
        let reservation: TranslateSlotReservation = stateLock.withLock { current in
            guard current.connections[id] != nil else { return .connectionClosed }
            guard current.activeTranslateCount < Self.maximumConcurrentTranslateTasks else {
                return .concurrencyLimited
            }
            current.activeTranslateCount += 1
            current.activeTaskTokens[id] = token
            return .reserved(timeoutSeconds: current.translateTimeoutSeconds)
        }
        let timeoutSeconds: TimeInterval
        switch reservation {
        case .connectionClosed:
            connection.cancel()
            return
        case .concurrencyLimited:
            logger?.event("bridge_translate", fields: ["status": "concurrency_limited"])
            send(.error(status: 429, message: "too many requests", code: "concurrency_limited"), on: connection, id: id, origin: origin)
            return
        case .reserved(let seconds):
            timeoutSeconds = seconds
        }
        let validatedLanguage = sourceLanguage
        let resolvedOriginScope = validatedPageOrigin
        logger?.event("bridge_translate", fields: ["count": String(texts.count)])
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.withLock { current in
                    if current.activeTaskTokens[id] == token {
                        current.activeTaskTokens.removeValue(forKey: id)
                        current.activeTasks.removeValue(forKey: id)
                    }
                    current.activeTranslateCount = max(0, current.activeTranslateCount - 1)
                }
            }
            let response: Response
            let translateHandler = self.handler
            do {
                let result = try await withThrowingTaskGroup(of: ExtensionBridgeTranslation.self) { group in
                    defer { group.cancelAll() }
                    group.addTask {
                        try await translateHandler(texts, validatedLanguage, resolvedOriginScope)
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(timeoutSeconds))
                        throw BridgeTranslateTimeoutError()
                    }
                    guard let first = try await group.next() else {
                        throw CancellationError()
                    }
                    return first
                }
                response = .json(status: 200, object: [
                    "translations": result.translations.map { $0 as Any },
                    "retry": result.retryIndexes
                ])
            } catch is BridgeTranslateTimeoutError {
                self.logger?.event("bridge_translate_failed", fields: ["reason": "timeout"])
                response = .error(status: 504, message: "timeout", code: "translate_timeout")
            } catch is CancellationError {
                self.cleanupConnection(id: id)
                self.queue.async { connection.cancel() }
                return
            } catch ExtensionBridgeError.translatorInactive {
                response = .error(status: 503, message: "inactive", code: "translator_inactive")
            } catch ExtensionBridgeError.translatorUnavailable {
                response = .error(status: 503, message: "unavailable", code: "translator_unavailable")
            } catch is CaptureError {
                // Screen locked / secure input / missing permission: the app
                // deliberately pauses all translation; the extension retries.
                response = .error(status: 503, message: "capture blocked", code: "capture_blocked")
            } catch {
                self.logger?.event("bridge_translate_failed", fields: [
                    "reason": Self.translateFailureToken(error)
                ])
                response = .error(status: 500, message: "translation failed", code: "translation_failed")
            }
            guard !Task.isCancelled else {
                self.cleanupConnection(id: id)
                self.queue.async { connection.cancel() }
                return
            }
            // Keep-Alive is disabled on POST /translate because watchDisconnect
            // has an active NWConnection.receive monitoring client aborts.
            self.queue.async {
                guard self.isConnectionTracked(id: id) else {
                    connection.cancel()
                    return
                }
                self.send(response, on: connection, id: id, origin: origin)
            }
        }
        let (shouldWatch, shouldCancelTask) = stateLock.withLock { current -> (Bool, Bool) in
            guard current.connections[id] != nil else { return (false, true) }
            guard current.activeTaskTokens[id] == token else { return (false, false) }
            current.activeTasks[id] = task
            return (true, false)
        }
        if shouldWatch {
            watchDisconnect(on: connection, id: id)
        } else if shouldCancelTask {
            task.cancel()
        }
    }

    private func watchDisconnect(on connection: NWConnection, id: ObjectIdentifier) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if isComplete || error != nil {
                self.cleanupConnection(id: id)
                connection.cancel()
            } else if self.stateLock.withLock({ $0.activeTasks[id] != nil }) {
                self.watchDisconnect(on: connection, id: id)
            }
        }
    }

    private static func normalizedPageOrigin(_ raw: Any) -> String? {
        guard let str = raw as? String,
              str.count <= 512,
              !str.isEmpty else { return nil }
        if str == "null" { return "opaque" }
        guard let components = URLComponents(string: str),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if let port = components.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    private func handleVideoASR(_ request: Request, on connection: NWConnection, id: ObjectIdentifier) {
        let origin = request.origin
        guard controlRateLimiter.allow() else {
            send(.error(status: 429, message: "too many requests", code: "rate_limited"), on: connection, id: id, origin: origin)
            return
        }
        var needed: Bool?
        if !request.body.isEmpty {
            guard let payload = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
                send(.error(status: 400, message: "bad request", code: "invalid_payload"), on: connection, id: id, origin: origin)
                return
            }
            if let rawNeeded = payload["needed"] {
                guard let value = rawNeeded as? Bool else {
                    send(.error(status: 400, message: "bad request", code: "invalid_payload"), on: connection, id: id, origin: origin)
                    return
                }
                needed = value
            }
        }
        logger?.event("video_asr_bridge", fields: [
            "needed": needed.map { $0 ? "1" : "0" } ?? "poll"
        ])
        let requestedNeeded = needed
        Task { [weak self] in
            guard let self else { return }
            let snapshot = await MainActor.run {
                if let requestedNeeded {
                    let allowed = !requestedNeeded || (self.autoTranslateEnabled() && self.videoTranslateEnabled())
                    if allowed {
                        self.videoASRSetNeeded(requestedNeeded)
                    }
                }
                return self.videoASRSnapshot()
            }
            self.queue.async {
                self.send(
                    .json(status: 200, object: snapshot.jsonObject()),
                    on: connection,
                    id: id,
                    origin: origin,
                    keepAlive: request.keepAlive,
                    trailingBuffer: request.trailingBuffer
                )
            }
        }
    }

    // MARK: - Responses

    private struct Response {
        let status: Int
        let contentType: String
        let body: Data
        var cors: Bool = true
        var origin: String? = nil

        static func json(status: Int, object: [String: Any], origin: String? = nil) -> Response {
            let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return Response(status: status, contentType: "application/json", body: body, origin: origin)
        }

        static func error(
            status: Int,
            message: String,
            code: String,
            cors: Bool = true,
            origin: String? = nil
        ) -> Response {
            let body = (try? JSONSerialization.data(withJSONObject: [
                "error": message,
                "code": code
            ])) ?? Data()
            return Response(status: status, contentType: "application/json", body: body, cors: cors, origin: origin)
        }
    }

    private func corsPreflightResponse(for origin: String?) -> Response {
        guard let origin, Self.allowedOrigins.contains(origin) else {
            return .error(status: 403, message: "forbidden", code: "invalid_origin")
        }
        return Response(status: 204, contentType: "text/plain", body: Data(), origin: origin)
    }

    private func send(
        _ response: Response,
        on connection: NWConnection,
        id: ObjectIdentifier? = nil,
        origin: String? = nil,
        keepAlive: Bool = false,
        trailingBuffer: Data = Data()
    ) {
        var head = "HTTP/1.1 \(response.status) \(Self.statusText(response.status))\r\n"
        head += "Content-Type: \(response.contentType)\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        if keepAlive {
            head += "Connection: keep-alive\r\n"
            head += "Keep-Alive: timeout=\(Int(Self.keepAliveTimeoutSeconds))\r\n"
        } else {
            head += "Connection: close\r\n"
        }
        if response.cors {
            let allow = origin ?? response.origin
            let echoed = allow.flatMap { Self.allowedOrigins.contains($0) ? $0 : nil } ?? Self.allowedOrigin
            head += "Access-Control-Allow-Origin: \(echoed)\r\n"
            head += "Access-Control-Allow-Methods: POST, GET, OPTIONS\r\n"
            head += "Access-Control-Allow-Headers: content-type\r\n"
            head += "Access-Control-Max-Age: 86400\r\n"
            head += "Vary: Origin\r\n"
        }
        head += "\r\n"
        let headData = Data(head.utf8)
        let completion: @Sendable (NWError?) -> Void = { [weak self] error in
            guard let self else {
                connection.cancel()
                return
            }
            guard keepAlive, error == nil, let id, self.isConnectionTracked(id: id) else {
                if let id { self.cleanupConnection(id: id) }
                connection.cancel()
                return
            }
            self.scheduleNextKeepAliveRequest(on: connection, id: id, buffer: trailingBuffer)
        }
        if response.body.isEmpty {
            connection.send(content: headData, completion: .contentProcessed(completion))
        } else {
            connection.batch {
                connection.send(content: headData, completion: .idempotent)
                connection.send(content: response.body, completion: .contentProcessed(completion))
            }
        }
    }

    private static func statusText(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 408: return "Request Timeout"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return "Status"
        }
    }
}

/// Minimal thread-safe token bucket guarding the bridge's translate endpoint.
/// Kept as a separate type so it can be unit tested directly.
final class BridgeRateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Double
    private let refillPerSecond: Double
    private let now: () -> TimeInterval
    private var tokens: Double
    private var lastRefill: TimeInterval

    init(
        capacity: Double,
        refillPerSecond: Double,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        let currentTime = now()
        self.capacity = capacity
        self.refillPerSecond = refillPerSecond
        self.now = now
        self.tokens = capacity
        self.lastRefill = currentTime
    }

    /// Consumes one token. Returns false when the caller should be throttled.
    func allow() -> Bool {
        allow(cost: 1)
    }

    func allow(cost: Double) -> Bool {
        let debit = max(1, cost)
        lock.lock()
        defer { lock.unlock() }
        let timestamp = now()
        let elapsed = max(0, timestamp - lastRefill)
        tokens = min(capacity, tokens + elapsed * refillPerSecond)
        lastRefill = timestamp
        guard tokens >= debit else { return false }
        tokens -= debit
        return true
    }
}
