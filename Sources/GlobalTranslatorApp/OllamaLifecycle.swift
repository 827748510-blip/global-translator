import Darwin
import Foundation
import GlobalTranslatorCore
import os

/// Result of a backend-switch lifecycle action. Reasons are fixed tokens, not
/// command output: brew may print local paths, and logs must stay metadata-only.
public enum OllamaLifecycleOutcome: Equatable, Sendable {
    case started
    case stopped
    case alreadyRunning
    case alreadyStopped
    case unsupported(String)
    case failed(String)

    public var logValue: String {
        switch self {
        case .started: return "started"
        case .stopped: return "stopped"
        case .alreadyRunning: return "already_running"
        case .alreadyStopped: return "already_stopped"
        case .unsupported(let reason): return "unsupported:\(reason)"
        case .failed(let reason): return "failed:\(reason)"
        }
    }
}

/// Controls only the Homebrew-managed Ollama service. The app never kills an
/// arbitrary `ollama serve` process it does not own, and never unloads models
/// through undocumented endpoints.
public protocol OllamaLifecycleControlling: Sendable {
    func suspend() async -> OllamaLifecycleOutcome
    func resume(baseURL: URL) async -> OllamaLifecycleOutcome
}

public struct NoopOllamaLifecycle: OllamaLifecycleControlling {
    public init() {}
    public func suspend() async -> OllamaLifecycleOutcome {
        .unsupported("lifecycle_not_configured")
    }
    public func resume(baseURL: URL) async -> OllamaLifecycleOutcome {
        .unsupported("lifecycle_not_configured")
    }
}

public struct OllamaCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let output: String

    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }
}

public enum OllamaCommandError: Error, Equatable, Sendable {
    case launchFailed
    case timedOut
}

public protocol OllamaCommandRunning: Sendable {
    func run(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> OllamaCommandResult
}

/// Executes an absolute executable directly, never through a shell. Runs on a
/// dedicated `DispatchQueue` (never blocking the Swift cooperative thread pool)
/// with task-cancellation propagation and bounded output capture.
public struct SystemOllamaCommandRunner: OllamaCommandRunning {
    static let maximumOutputBytes = 256 * 1024

    private static let runnerQueue = DispatchQueue(
        label: "GlobalTranslator.ollamaCommandRunner",
        qos: .utility,
        attributes: .concurrent
    )

    private final class CancellationState: @unchecked Sendable {
        struct Storage: @unchecked Sendable {
            var process: Process?
            var cancelled = false
            var terminated = false
        }

        private let state = OSAllocatedUnfairLock(initialState: Storage())
        private let semaphore = DispatchSemaphore(value: 0)

        func attach(_ process: Process) -> Bool {
            state.withLock { current in
                if current.cancelled { return false }
                current.process = process
                return true
            }
        }

        func cancel() {
            let proc = state.withLock { current -> Process? in
                current.cancelled = true
                return current.process
            }
            if let proc, proc.isRunning {
                proc.terminate()
            }
            semaphore.signal()
        }

        func signalTermination() {
            state.withLock { $0.terminated = true }
            semaphore.signal()
        }

        func wait(timeout: TimeInterval) -> Bool {
            if state.withLock({ $0.cancelled || $0.terminated }) {
                return false
            }
            let result = semaphore.wait(timeout: .now() + max(timeout, 0.05))
            if state.withLock({ $0.terminated || $0.cancelled }) {
                return false
            }
            return result == .timedOut
        }

        func waitForTermination(timeout: TimeInterval) -> Bool {
            if state.withLock({ $0.terminated }) { return true }
            let deadline = Date().addingTimeInterval(max(timeout, 0.05))
            while Date() < deadline {
                if state.withLock({ $0.terminated }) { return true }
                _ = semaphore.wait(timeout: .now() + 0.02)
            }
            return state.withLock { $0.terminated }
        }

        var isCancelled: Bool {
            state.withLock { $0.cancelled }
        }

        func detach() {
            state.withLock { $0.process = nil }
        }
    }

    public init() {}

    public func run(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> OllamaCommandResult {
        try Task.checkCancellation()
        let cancelState = CancellationState()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                Self.runnerQueue.async {
                    do {
                        let result = try Self.runBlocking(
                            executable: executable,
                            arguments: arguments,
                            timeout: timeout,
                            cancelState: cancelState
                        )
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelState.cancel()
        }
    }

    static func sanitizedEnvironment(
        source: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "HOMEBREW_NO_AUTO_UPDATE": "1",
            "HOMEBREW_NO_ANALYTICS": "1",
            "HOMEBREW_NO_INSTALL_CLEANUP": "1"
        ]
        for key in ["PATH", "HOME", "USER", "TMPDIR", "LANG"] {
            if let value = source[key], !value.isEmpty {
                env[key] = value
            }
        }
        return env
    }

    /// Synchronous on purpose: invoked on `runnerQueue`, off the Swift
    /// cooperative thread pool.
    private nonisolated static func runBlocking(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval,
        cancelState: CancellationState
    ) throws -> OllamaCommandResult {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = sanitizedEnvironment()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice

        let buffer = OSAllocatedUnfairLock(initialState: Data())
        let readHandle = pipe.fileHandleForReading
        let limit = maximumOutputBytes
        readHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            buffer.withLock { data in
                guard data.count < limit else { return }
                data.append(chunk.prefix(limit - data.count))
            }
        }
        process.terminationHandler = { _ in
            cancelState.signalTermination()
        }
        defer {
            process.terminationHandler = nil
            readHandle.readabilityHandler = nil
            cancelState.detach()
        }

        guard cancelState.attach(process) else {
            throw CancellationError()
        }

        do {
            try process.run()
        } catch {
            throw OllamaCommandError.launchFailed
        }

        let timedOut = cancelState.wait(timeout: timeout)
        if timedOut || cancelState.isCancelled || process.isRunning {
            if process.isRunning {
                process.terminate()
                let grace: TimeInterval = cancelState.isCancelled ? 0.4 : 1.0
                if !cancelState.waitForTermination(timeout: grace) && process.isRunning {
                    let pid = process.processIdentifier
                    if pid > 0 {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                    _ = cancelState.waitForTermination(timeout: 0.5)
                }
            }
            // Skip blocking `readToEnd()` on timeout or cancellation so an
            // inherited grandchild FD cannot wedge this worker thread.
            readHandle.readabilityHandler = nil
            throw cancelState.isCancelled ? CancellationError() : OllamaCommandError.timedOut
        }

        readHandle.readabilityHandler = nil
        let remaining = (try? readHandle.readToEnd()) ?? Data()
        if !remaining.isEmpty {
            buffer.withLock { data in
                guard data.count < limit else { return }
                data.append(remaining.prefix(limit - data.count))
            }
        }
        let data = buffer.withLock { $0 }
        return OllamaCommandResult(
            exitCode: process.terminationStatus,
            output: String(decoding: data, as: UTF8.self)
        )
    }
}

public typealias OllamaReadinessProbe = @Sendable (URL) async -> Bool

/// Serializes `brew services` mutations so a fast cloud↔local toggle cannot
/// interleave stop/start commands. Only a Homebrew service is managed.
public actor HomebrewOllamaLifecycle: OllamaLifecycleControlling {
    private static let defaultReadinessSession: URLSession = LoopbackURLSessionFactory.makeSession(
        requestTimeout: 1,
        resourceTimeout: 2
    )

    private let brewURL: URL?
    private let runner: any OllamaCommandRunning
    private let commandTimeout: TimeInterval
    private let waitTimeout: TimeInterval
    private let statusPollInterval: Duration
    private let readinessProbe: OllamaReadinessProbe
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public static func defaultReadinessProbe(_ url: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.timeoutInterval = 1
        guard let (_, response) = try? await defaultReadinessSession.data(for: request),
              let http = response as? HTTPURLResponse else {
            return false
        }
        return (200..<300).contains(http.statusCode)
    }

    public init(
        brewURL: URL? = HomebrewOllamaLifecycle.discoverBrew(),
        runner: any OllamaCommandRunning = SystemOllamaCommandRunner(),
        commandTimeout: TimeInterval = 75,
        waitTimeout: TimeInterval = 15,
        statusPollInterval: Duration = .seconds(1),
        readinessProbe: @escaping OllamaReadinessProbe = HomebrewOllamaLifecycle.defaultReadinessProbe
    ) {
        self.brewURL = brewURL
        self.runner = runner
        self.commandTimeout = commandTimeout
        self.waitTimeout = waitTimeout
        self.statusPollInterval = statusPollInterval
        self.readinessProbe = readinessProbe
    }

    /// Homebrew may live under either Apple Silicon or Intel prefixes.
    /// Validates owner (current user or root), non-group/world-writable,
    /// non-symlink, and trusted ancestor chain before returning a candidate.
    public static func discoverBrew(
        candidates: [String] = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
    ) -> URL? {
        for path in candidates {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.isExecutableFile(atPath: path),
               WhisperCppLocator.isTrustedLocalFile(url, requireExecutable: true, allowSymlink: false) {
                return url
            }
        }
        return nil
    }

    public func suspend() async -> OllamaLifecycleOutcome {
        await acquire()
        defer { release() }
        switch await serviceStatus() {
        case .running:
            guard let brewURL else { return .unsupported("brew_not_found") }
            let result: OllamaCommandResult
            do {
                result = try await runner.run(
                    executable: brewURL,
                    // --keep preserves the LaunchAgent, so a registered login
                    // item survives an app quit/restart while Ollama is paused.
                    arguments: ["services", "stop", "--keep", "ollama"],
                    timeout: commandTimeout
                )
            } catch let error as OllamaCommandError {
                return .failed(error == .timedOut ? "stop_timeout" : "stop_launch_failed")
            } catch {
                return .failed("stop_launch_failed")
            }
            guard result.exitCode == 0 else {
                return .failed("stop_exit_\(result.exitCode)")
            }
            return await waitForRunning(false) ? .stopped : .failed("stop_not_observed")
        case .stopped:
            return .alreadyStopped
        case .unavailable:
            return .unsupported("brew_service_unavailable")
        case .failed(let reason):
            return .failed(reason)
        }
    }

    public func resume(baseURL: URL) async -> OllamaLifecycleOutcome {
        await acquire()
        defer { release() }
        switch await serviceStatus() {
        case .running:
            return .alreadyRunning
        case .stopped(let registered):
            guard let brewURL else { return .unsupported("brew_not_found") }
            // `--keep` leaves a registered service registered across process
            // and app restarts. A service that was never registered starts via
            // `run`, which deliberately does not add a login item.
            let command = registered ? "start" : "run"
            let result: OllamaCommandResult
            do {
                result = try await runner.run(
                    executable: brewURL,
                    arguments: ["services", command, "ollama"],
                    timeout: commandTimeout
                )
            } catch let error as OllamaCommandError {
                return .failed(error == .timedOut ? "start_timeout" : "start_launch_failed")
            } catch {
                return .failed("start_launch_failed")
            }
            guard result.exitCode == 0 else {
                return .failed("start_exit_\(result.exitCode)")
            }
            guard await waitForRunning(true) else {
                return .failed("start_not_observed")
            }
            guard let readyURL = Self.readinessURL(for: baseURL),
                  await waitForReady(readyURL) else {
                return .failed("start_http_not_ready")
            }
            return .started
        case .unavailable:
            return .unsupported("brew_service_unavailable")
        case .failed(let reason):
            return .failed(reason)
        }
    }

    /// Ollama's OpenAI-compatible base ends in `/v1`; the readiness endpoint is
    /// the native `/api/tags`. Probing it prevents the controller from running a
    /// health check while launchd has reported a PID but the HTTP server is not
    /// listening yet.
    static func readinessURL(for baseURL: URL) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.path = "/api/tags"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private enum ServiceStatus {
        case running(pid: Int?)
        case stopped(registered: Bool)
        case unavailable
        case failed(String)
    }

    private struct BrewServiceInfo: Decodable {
        let running: Bool?
        let loaded: Bool?
        let registered: Bool?
        let pid: Int?
    }

    private func serviceStatus() async -> ServiceStatus {
        guard let brewURL else { return .unavailable }
        let result: OllamaCommandResult
        do {
            result = try await runner.run(
                executable: brewURL,
                arguments: ["services", "info", "ollama", "--json"],
                timeout: commandTimeout
            )
        } catch let error as OllamaCommandError {
            return .failed(error == .timedOut ? "status_timeout" : "status_launch_failed")
        } catch {
            return .failed("status_launch_failed")
        }
        guard result.exitCode == 0 else { return .unavailable }
        guard let data = result.output.data(using: .utf8),
              let services = try? JSONDecoder().decode([BrewServiceInfo].self, from: data),
              let service = services.first else {
            return .unavailable
        }
        let running = service.running == true || service.loaded == true && service.pid != nil
        return running
            ? .running(pid: service.pid)
            : .stopped(registered: service.registered == true)
    }

    private func waitForRunning(_ expected: Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(max(waitTimeout, 0.1))
        var backoff = min(statusPollInterval, .milliseconds(100))
        let maxInterval = statusPollInterval
        while Date() < deadline {
            guard !Task.isCancelled else { return false }
            switch await serviceStatus() {
            case .running where expected:
                return true
            case .stopped where !expected:
                return true
            case .failed:
                return false
            case .unavailable:
                return false
            case .running, .stopped:
                break
            }
            try? await Task.sleep(for: backoff)
            backoff = min(backoff * 2, maxInterval)
        }
        return false
    }

    private func waitForReady(_ url: URL) async -> Bool {
        let deadline = Date().addingTimeInterval(max(waitTimeout, 0.1))
        var backoff = min(statusPollInterval, .milliseconds(100))
        let maxInterval = statusPollInterval
        while Date() < deadline {
            guard !Task.isCancelled else { return false }
            if await readinessProbe(url) { return true }
            try? await Task.sleep(for: backoff)
            backoff = min(backoff * 2, maxInterval)
        }
        return false
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
            return
        }
        waiters.removeFirst().resume()
    }
}
