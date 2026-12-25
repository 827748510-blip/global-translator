import Darwin
import Foundation
import GlobalTranslatorCore

/// One translatable text node discovered inside a web page.
public struct InPageText: Equatable, Sendable {
    public let nodeID: String
    public let id: UUID
    public let text: String
    public let sourceLanguage: TranslationSourceLanguage?

    public init(nodeID: String, id: UUID, text: String, sourceLanguage: TranslationSourceLanguage? = nil) {
        self.nodeID = nodeID
        self.id = id
        self.text = text
        self.sourceLanguage = sourceLanguage
    }
}

/// A translated replacement to write back into the page.
public struct InPageReplacement: Equatable, Sendable {
    public let nodeID: String
    public let text: String

    public init(nodeID: String, text: String) {
        self.nodeID = nodeID
        self.text = text
    }
}

/// Fixed error codes for CDP failures. Never carries raw webpage JS exception
/// text so sensitive page content cannot leak into application logs.
public enum CDPErrorCode: String, Equatable, Sendable {
    case scriptException = "cdp_script_exception"
    case extractFailed = "cdp_extract_failed"
    case untrustedWebSocketURL = "cdp_untrusted_ws_url"
    case missingRootFrame = "cdp_missing_root_frame"
    case missingContextID = "cdp_missing_context_id"
    case rpcFailed = "cdp_rpc_failed"
    case timeout = "cdp_timeout"
    case connectionClosed = "cdp_connection_closed"
}

public enum CDPError: Error, Equatable, Sendable {
    case failed(CDPErrorCode)

    public var errorCode: CDPErrorCode {
        switch self {
        case .failed(let code):
            return code
        }
    }
}

/// In-place translation surface: replaces page text (including buttons)
/// directly in the DOM instead of drawing overlay bubbles.
public protocol InPageTranslating: AnyObject, Sendable {
    /// Cheap check used to route browser windows away from overlay bubbles.
    /// `windowPID` identifies the process owning the focused window: only
    /// windows owned by the debug-enabled browser instance are translated
    /// in-page — windows from any other browser process (same bundle
    /// identifier, no debug port) must fall through to the bubble pipeline.
    /// Callers pass <= 0 when the window's process is unknown.
    func isApplicable(bundleIdentifier: String, windowPID: Int32) async -> Bool
    func extract(windowRevision: UInt64) async throws -> [InPageText]
    func apply(_ replacements: [InPageReplacement]) async throws
}

protocol CDPWebSocketTransport: Sendable {
    func sendText(_ text: String) async throws
    func receiveMessage() async throws -> Data
    func close()
}

private final class URLSessionWebSocketAdapter: CDPWebSocketTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func sendText(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func receiveMessage() async throws -> Data {
        while true {
            let message = try await task.receive()
            switch message {
            case .string(let text):
                return Data(text.utf8)
            case .data(let bytes):
                return bytes
            @unknown default:
                continue
            }
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

/// Single-reader multiplexed CDP RPC client. Routes incoming responses by
/// JSON-RPC `id` so concurrent callers on the same WebSocket never steal or
/// discard each other's responses.
actor CDPWebSocketClient {
    private let transport: any CDPWebSocketTransport
    private var nextRPCID = 1
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var readerTask: Task<Void, Never>?
    private var closed = false

    init(transport: any CDPWebSocketTransport) {
        self.transport = transport
    }

    func sendRawRPC(
        method: String,
        paramsData: Data,
        timeoutSeconds: Double = 15
    ) async throws -> Data {
        try Task.checkCancellation()
        guard !closed else { throw CDPError.failed(.connectionClosed) }
        ensureReaderStarted()
        let requestID = allocateID()
        let paramsObject = try JSONSerialization.jsonObject(with: paramsData)
        let body: [String: Any] = ["id": requestID, "method": method, "params": paramsObject]
        let encoded = try JSONSerialization.data(withJSONObject: body)
        let text = String(decoding: encoded, as: UTF8.self)
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(timeoutSeconds, 0.05)))
            } catch {
                return
            }
            await self?.failPending(id: requestID, with: CDPError.failed(.timeout))
        }
        defer { timeoutTask.cancel() }

        let responseData: Data = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                registerAndSend(id: requestID, payload: text, continuation: continuation)
            }
        }, onCancel: {
            Task { await self.failPending(id: requestID, with: CancellationError()) }
        })

        guard let object = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw CDPError.failed(.rpcFailed)
        }
        if object["error"] != nil {
            throw CDPError.failed(.rpcFailed)
        }
        let resultObject = object["result"] as? [String: Any] ?? [:]
        return try JSONSerialization.data(withJSONObject: resultObject)
    }

    func close() {
        guard !closed else { return }
        closed = true
        readerTask?.cancel()
        readerTask = nil
        let remaining = pending
        pending.removeAll()
        for continuation in remaining.values {
            continuation.resume(throwing: CDPError.failed(.connectionClosed))
        }
        transport.close()
    }

    private func allocateID() -> Int {
        let id = nextRPCID
        nextRPCID &+= 1
        if nextRPCID <= 0 { nextRPCID = 1 }
        return id
    }

    private func ensureReaderStarted() {
        guard readerTask == nil else { return }
        let transport = self.transport
        readerTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let payload = try await transport.receiveMessage()
                    guard let self else { return }
                    await self.handleIncoming(payload)
                } catch {
                    guard let self else { return }
                    await self.handleTransportFailure(error)
                    return
                }
            }
        }
    }

    private func registerAndSend(
        id: Int,
        payload: String,
        continuation: CheckedContinuation<Data, Error>
    ) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }
        if closed {
            continuation.resume(throwing: CDPError.failed(.connectionClosed))
            return
        }
        pending[id] = continuation
        let transport = self.transport
        Task { [weak self] in
            do {
                try await transport.sendText(payload)
            } catch {
                await self?.failPending(id: id, with: error)
            }
        }
    }

    private func handleIncoming(_ payload: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let identifier = object["id"] as? Int,
              let continuation = pending.removeValue(forKey: identifier) else {
            return
        }
        continuation.resume(returning: payload)
    }

    private func failPending(id: Int, with error: Error) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
    }

    private func handleTransportFailure(_ error: Error) {
        closed = true
        readerTask = nil
        let remaining = pending
        pending.removeAll()
        for continuation in remaining.values {
            continuation.resume(throwing: error)
        }
        transport.close()
    }
}

/// Chromium DevTools Protocol client. Requires the browser to run with
/// `--remote-debugging-port=<port>`; unavailable endpoints simply fall back
/// to the overlay-bubble pipeline.
public actor CDPInPageTranslator: InPageTranslating {
    private static let maximumNodeIdentifiers = 2_000

    private let port: UInt16
    private let browserBundleIdentifiers: Set<String>
    private let urlSession: URLSession
    private var lastProbeAt: Date?
    private var lastProbeResult = false
    private var browserPID: Int32?
    private var nodeIdentifiers: [String: UUID] = [:]
    private var cachedSession: IsolatedSession?

    private struct IsolatedSession {
        let targetID: String
        let webSocketURL: String
        let transport: any CDPWebSocketTransport
        let client: CDPWebSocketClient
        let contextID: Int
    }

    deinit {
        cachedSession?.transport.close()
        urlSession.invalidateAndCancel()
    }

    public init(port: UInt16 = 9_222) {
        self.port = port
        self.browserBundleIdentifiers = ChromiumBrowserBundles.identifiers
        self.urlSession = LoopbackURLSessionFactory.makeSession(
            requestTimeout: 5,
            resourceTimeout: 10
        )
    }

    public func isApplicable(bundleIdentifier: String, windowPID: Int32) async -> Bool {
        guard browserBundleIdentifiers.contains(bundleIdentifier) else { return false }
        if let lastProbeAt, Date().timeIntervalSince(lastProbeAt) < 5 {
            return lastProbeResult && owns(windowPID: windowPID)
        }
        let available = await Self.probe(port: port, session: urlSession)
        browserPID = available ? await fetchBrowserPID() : nil
        lastProbeAt = Date()
        lastProbeResult = available
        return available && owns(windowPID: windowPID)
    }

    /// Only the browser instance exposing the debug port owned by the current
    /// OS user gets in-page translation; unknown PIDs or missing browser PIDs
    /// fail closed so normal/foreign windows fall through to the bubble
    /// pipeline instead of risking misattribution.
    private func owns(windowPID: Int32) -> Bool {
        guard windowPID > 0, let browserPID else { return false }
        return browserPID == windowPID
    }

    private static func isOwnedByCurrentUser(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let read = Darwin.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard read == size else { return false }
        return info.pbi_uid == getuid()
    }

    static func validatedWebSocketURL(_ raw: String, port: UInt16) -> URL? {
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "ws",
              components.user == nil,
              components.password == nil,
              let host = components.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1"].contains(host),
              components.port == Int(port),
              components.path.hasPrefix("/devtools/") else {
            return nil
        }
        return components.url
    }

    /// Main-process PID of the debug-enabled browser, resolved through the
    /// browser-level DevTools target (`SystemInfo.getProcessInfo`).
    private func fetchBrowserPID() async -> Int32? {
        guard let versionURL = URL(string: "http://127.0.0.1:\(port)/json/version"),
              let (data, response) = try? await urlSession.data(from: versionURL),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let webSocketURL = object["webSocketDebuggerUrl"] as? String,
              Self.validatedWebSocketURL(webSocketURL, port: port) != nil,
              let payload = try? await rpc(webSocketURL: webSocketURL, method: "SystemInfo.getProcessInfo", params: [:]),
              let processes = payload["processInfo"] as? [[String: Any]] else { return nil }
        for process in processes where process["type"] as? String == "browser" {
            if let id = process["id"] as? Int {
                let candidate = Int32(clamping: id)
                guard Self.isOwnedByCurrentUser(pid: candidate) else { return nil }
                return candidate
            }
        }
        return nil
    }

    public func extract(windowRevision: UInt64) async throws -> [InPageText] {
        // Only the OS-focused, visible tab of the browser is translated —
        // other CDP targets (background tabs, automation browsers sharing the
        // debug port) are skipped so the wrong page is never rewritten.
        var targets = try await pageTargets()
        if let activeID = activePageIdentifier,
           let activeIndex = targets.firstIndex(where: { $0.identifier == activeID }),
           activeIndex > 0 {
            let active = targets.remove(at: activeIndex)
            targets.insert(active, at: 0)
        }
        for page in targets {
            let focused = try await evaluateInIsolatedWorld(page: page, expression: Self.focusScript)
            guard Self.resultValue(focused) as? Bool == true else { continue }
            if activePageIdentifier != page.identifier || extractionTargetURL != page.url {
                nodeIdentifiers.removeAll(keepingCapacity: true)
            }
            activePageIdentifier = page.identifier
            extractionTargetURL = page.url
            return try await extractTexts(from: page)
        }
        return []
    }

    private var extractionTargetURL: String?
    private var activePageIdentifier: String?

    private func extractTexts(from page: PageTarget) async throws -> [InPageText] {
        let payload = try await evaluateInIsolatedWorld(page: page, expression: Self.extractScript)
        if payload["exceptionDetails"] != nil {
            throw CDPError.failed(.scriptException)
        }
        guard let value = Self.resultValue(payload) as? String,
              let decoded = try? JSONSerialization.jsonObject(with: Data(value.utf8)) else { return [] }
        if let failure = decoded as? [String: Any], failure["error"] != nil {
            throw CDPError.failed(.extractFailed)
        }
        guard let entries = decoded as? [[String: Any]] else { return [] }
        var seenNodeIDs: Set<String> = []
        var collected: [InPageText] = []
        collected.reserveCapacity(min(entries.count, 200))
        for entry in entries.prefix(200) {
            guard let nodeID = entry["id"] as? String,
                  !nodeID.isEmpty,
                  seenNodeIDs.insert(nodeID).inserted,
                  let text = entry["text"] as? String,
                  !text.isEmpty,
                  text.count <= 4_000 else { continue }
            let id = nodeIdentifier(for: nodeID)
            collected.append(InPageText(
                nodeID: nodeID,
                id: id,
                text: text,
                sourceLanguage: (entry["sourceLanguage"] as? String).flatMap(TranslationSourceLanguage.init)
            ))
        }
        return collected
    }

    public func apply(_ replacements: [InPageReplacement]) async throws {
        guard !replacements.isEmpty else { return }
        let targets = try await pageTargets()
        let page = targets.first { $0.identifier == activePageIdentifier }
            ?? targets.first { $0.url == extractionTargetURL }
        guard let page else { return }
        let pairs = replacements.compactMap { replacement -> (String, String)? in
            let text = replacement.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : (replacement.nodeID, text)
        }
        let map = Dictionary(pairs, uniquingKeysWith: { _, latest in latest })
        let expression = try Self.applyExpression(for: map)
        let payload = try await evaluateInIsolatedWorld(page: page, expression: expression)
        _ = Self.resultValue(payload)
    }

    static func applyExpression(for replacements: [String: String]) throws -> String {
        let json = try JSONSerialization.data(withJSONObject: replacements)
        return "(() => { const m = \(String(decoding: json, as: UTF8.self));"
            + " let applied = 0;"
            + " if (window.__gtTranslator) { for (const id in m) {"
            + " const node = window.__gtTranslator.nodes[id];"
            + " if (node && node.isConnected) { const original = node.nodeValue; const trimmed = original.trim();"
            + " if (trimmed && window.__gtTranslator.requested[id] === trimmed) {"
            + " window.__gtTranslator.entries[id] = { source: trimmed, translation: m[id] };"
            + " node.nodeValue = original.replace(trimmed, () => m[id]); applied++; } } } }"
            + " return String(applied); })()"
    }

    // MARK: - Plumbing

    private func nodeIdentifier(for nodeID: String) -> UUID {
        if let existing = nodeIdentifiers[nodeID] { return existing }
        if nodeIdentifiers.count >= Self.maximumNodeIdentifiers {
            nodeIdentifiers.removeAll(keepingCapacity: true)
        }
        let fresh = UUID()
        nodeIdentifiers[nodeID] = fresh
        return fresh
    }

    private struct PageTarget {
        let identifier: String
        let url: String
        let kind: String
        let webSocketURL: String
    }

    private func pageTargets() async throws -> [PageTarget] {
        guard let url = URL(string: "http://127.0.0.1:\(port)/json/list") else { return [] }
        let (data, response) = try await urlSession.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let targets = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return targets.compactMap { target in
            guard let identifier = target["id"] as? String,
                  let webSocketURL = target["webSocketDebuggerUrl"] as? String,
                  Self.validatedWebSocketURL(webSocketURL, port: port) != nil,
                  let kind = target["type"] as? String, kind == "page",
                  let pageURL = target["url"] as? String, pageURL.hasPrefix("http") else { return nil }
            return PageTarget(identifier: identifier, url: pageURL, kind: kind, webSocketURL: webSocketURL)
        }
    }

    private func sendRPC(
        on client: CDPWebSocketClient,
        method: String,
        params: [String: Any]
    ) async throws -> [String: Any] {
        let paramsData = try JSONSerialization.data(withJSONObject: params)
        let resultData = try await client.sendRawRPC(method: method, paramsData: paramsData)
        return (try JSONSerialization.jsonObject(with: resultData) as? [String: Any]) ?? [:]
    }

    private func evaluateInIsolatedWorld(page: PageTarget, expression: String) async throws -> [String: Any] {
        if let cached = cachedSession,
           cached.targetID == page.identifier,
           cached.webSocketURL == page.webSocketURL {
            do {
                return try await sendRPC(on: cached.client, method: "Runtime.evaluate", params: [
                    "expression": expression,
                    "contextId": cached.contextID,
                    "returnByValue": true
                ])
            } catch {
                await cached.client.close()
                if cachedSession?.client === cached.client {
                    cachedSession = nil
                }
            }
        } else if let stale = cachedSession {
            await stale.client.close()
            if cachedSession?.client === stale.client {
                cachedSession = nil
            }
        }

        let session = try await openIsolatedSession(for: page)
        if let previous = cachedSession {
            await previous.client.close()
        }
        cachedSession = session
        do {
            return try await sendRPC(on: session.client, method: "Runtime.evaluate", params: [
                "expression": expression,
                "contextId": session.contextID,
                "returnByValue": true
            ])
        } catch {
            await session.client.close()
            if cachedSession?.client === session.client {
                cachedSession = nil
            }
            throw error
        }
    }

    private func openIsolatedSession(for page: PageTarget) async throws -> IsolatedSession {
        guard let url = Self.validatedWebSocketURL(page.webSocketURL, port: port) else {
            throw CDPError.failed(.untrustedWebSocketURL)
        }
        let webSocket = urlSession.webSocketTask(with: url)
        webSocket.resume()
        let transport = URLSessionWebSocketAdapter(task: webSocket)
        let client = CDPWebSocketClient(transport: transport)
        do {
            let frameTree = try await sendRPC(on: client, method: "Page.getFrameTree", params: [:])
            guard let frame = frameTree["frameTree"] as? [String: Any],
                  let rootFrame = frame["frame"] as? [String: Any],
                  let frameID = rootFrame["id"] as? String, !frameID.isEmpty else {
                throw CDPError.failed(.missingRootFrame)
            }
            let world = try await sendRPC(on: client, method: "Page.createIsolatedWorld", params: [
                "frameId": frameID,
                "worldName": "GlobalTranslatorIsolated",
                "grantUniveralAccess": false
            ])
            guard let contextID = world["executionContextId"] as? Int else {
                throw CDPError.failed(.missingContextID)
            }
            return IsolatedSession(
                targetID: page.identifier,
                webSocketURL: page.webSocketURL,
                transport: transport,
                client: client,
                contextID: contextID
            )
        } catch {
            await client.close()
            throw error
        }
    }

    private func rpc(webSocketURL: String, method: String, params: [String: Any]) async throws -> [String: Any] {
        guard let url = Self.validatedWebSocketURL(webSocketURL, port: port) else {
            throw CDPError.failed(.untrustedWebSocketURL)
        }
        let webSocket = urlSession.webSocketTask(with: url)
        webSocket.resume()
        let client = CDPWebSocketClient(transport: URLSessionWebSocketAdapter(task: webSocket))
        do {
            let result = try await sendRPC(on: client, method: method, params: params)
            await client.close()
            return result
        } catch {
            await client.close()
            throw error
        }
    }

    private static func probe(port: UInt16, session: URLSession) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/json/version") else { return false }
        do {
            let (_, response) = try await session.data(from: url)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private static func resultValue(_ payload: [String: Any]) -> Any? {
        (payload["result"] as? [String: Any])?["value"]
    }

    private static let focusScript = """
    document.hasFocus() && document.visibilityState === 'visible'
    """

    static let extractScript = """
    (() => {
      try {
      if (!window.__gtTranslator) window.__gtTranslator = { nodes: {}, nodeIds: new WeakMap(), next: 0 };
      const store = window.__gtTranslator;
      if (!store.entries) store.entries = {};
      if (!store.requested) store.requested = {};
      if (!store.nodeIds) {
        store.nodeIds = new WeakMap();
        for (const existing in store.nodes) {
          const n = store.nodes[existing];
          if (n) store.nodeIds.set(n, existing);
        }
      }
      const rawLang = document.documentElement.lang || '';
      const match = /^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{1,8})*$/.exec(rawLang);
      const pageLang = rawLang.length <= 63 && match && match[0] === rawLang ? rawLang.toLowerCase() : null;
      const parts = (pageLang || '').split('-');
      const script = parts[1] && parts[1].length === 4 ? parts[1] : null;
      const foreignCJKPage = parts[0] === 'ja' || parts[0] === 'ko' ||
        (parts[0] === 'zh' && script !== 'hans' &&
          (script === 'hant' || ['tw', 'hk', 'mo'].includes(parts[script ? 2 : 1])));
      const results = [];
      const pendingWrites = [];
      const skipped = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'CODE', 'PRE', 'TEXTAREA']);
      const walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT);
      let node;
      while ((node = walker.nextNode())) {
        const original = node.nodeValue || '';
        const text = original.trim();
        if (text.length < 2) continue;
        if (!/\\p{L}/u.test(text)) continue;
        const kana = /[\\u3040-\\u30FF\\u31F0-\\u31FF]/.test(text);
        const hangul = /[\\u1100-\\u11FF\\u3130-\\u318F\\uAC00-\\uD7AF]/.test(text);
        const cjk = /[\\u3400-\\u4DBF\\u4E00-\\u9FFF\\uF900-\\uFAFF]/.test(text);
        if (cjk && !kana && !hangul && !foreignCJKPage && !/[A-Za-z]/.test(text)) continue;
        const element = node.parentElement;
        if (!element || skipped.has(element.tagName)) continue;
        if (element.closest && element.closest('[contenteditable="true"], [contenteditable=""]')) continue;
        const rect = element.getBoundingClientRect();
        if (rect.width < 4 || rect.height < 4) continue;
        const style = getComputedStyle(element);
        if (style.visibility === 'hidden' || style.display === 'none' || Number(style.opacity) === 0) continue;
        let id = store.nodeIds.get(node);
        if (id == null) {
          id = String(store.next++);
          store.nodes[id] = node;
          store.nodeIds.set(node, id);
        }
        const entry = store.entries[id];
        if (entry && entry.translation === text) continue;
        if (entry && entry.source === text) {
          pendingWrites.push([node, original.replace(text, () => entry.translation)]);
          continue;
        }
        store.requested[id] = text;
        results.push({ id: id, text: text, sourceLanguage: pageLang });
        if (results.length >= 200) break;
      }
      for (let i = 0; i < pendingWrites.length; i++) {
        pendingWrites[i][0].nodeValue = pendingWrites[i][1];
      }
      return JSON.stringify(results);
      } catch (error) { return JSON.stringify({ error: 'extract_failed' }); }
    })()
    """
}
