import Foundation
import GlobalTranslatorCore

public protocol MonotonicClock: Sendable {
    func now() -> TimeInterval
}

public struct SystemMonotonicClock: MonotonicClock, Sendable {
    public init() {}

    public func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}

public protocol TranslationSleeper: Sendable {
    func sleep(for seconds: TimeInterval) async throws
}

public struct TaskTranslationSleeper: TranslationSleeper, Sendable {
    public init() {}

    public func sleep(for seconds: TimeInterval) async throws {
        let bounded = max(0, seconds)
        let nanoseconds = UInt64(min(bounded, Double(UInt64.max) / 1_000_000_000) * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

public actor CircuitBreaker {
    public static let maximumRetryAfter: TimeInterval = 300

    public let failureThreshold: Int
    public let openDuration: TimeInterval

    private enum State {
        case closed
        case open(until: TimeInterval)
        case halfOpen(probeInFlight: Bool)
    }

    private let clock: any MonotonicClock
    private var state: State = .closed
    private var consecutiveFailures = 0

    public init(
        clock: any MonotonicClock = SystemMonotonicClock(),
        failureThreshold: Int = 3,
        openDuration: TimeInterval = 30
    ) {
        self.clock = clock
        self.failureThreshold = max(1, failureThreshold)
        self.openDuration = max(0, openDuration)
    }

    public func check() throws {
        let now = clock.now()
        expireOpenIfNeeded(now: now)
        switch state {
        case .closed:
            return
        case .open(let until):
            throw TranslationCoordinatorError.circuitOpen(retryAfter: max(0, until - now))
        case .halfOpen(let probeInFlight):
            if probeInFlight {
                throw TranslationCoordinatorError.circuitOpen(retryAfter: max(min(openDuration, 5), 0.1))
            }
            state = .halfOpen(probeInFlight: true)
        }
    }

    /// Releases the single half-open probe slot if the probe task was cancelled
    /// or aborted before producing a backend outcome.
    public func cancelProbe() {
        if case .halfOpen(true) = state {
            state = .halfOpen(probeInFlight: false)
        }
    }

    public func recordSuccess() {
        consecutiveFailures = 0
        state = .closed
    }

    public func recordFailure() {
        let now = clock.now()
        expireOpenIfNeeded(now: now)
        switch state {
        case .open:
            return
        case .halfOpen:
            consecutiveFailures = max(consecutiveFailures, failureThreshold)
            state = .open(until: now + openDuration)
        case .closed:
            consecutiveFailures += 1
            if consecutiveFailures >= failureThreshold {
                state = .open(until: now + openDuration)
            }
        }
    }

    public func recordFailure(_ error: TranslationError) {
        let now = clock.now()
        expireOpenIfNeeded(now: now)
        if case .rateLimited(let retryAfter) = error,
           let retryAfter,
           retryAfter.isFinite,
           retryAfter > 0 {
            let clamped = min(retryAfter, Self.maximumRetryAfter)
            let until = now + clamped
            if case .open(let existing) = state, existing >= until {
                return
            }
            consecutiveFailures = max(consecutiveFailures, failureThreshold)
            state = .open(until: until)
            return
        }
        recordFailure()
    }

    public func reset() {
        consecutiveFailures = 0
        state = .closed
    }

    public var isOpen: Bool {
        if case .open(let until) = state {
            return until > clock.now()
        }
        return false
    }

    public var isHalfOpen: Bool {
        let now = clock.now()
        switch state {
        case .halfOpen:
            return true
        case .open(let until):
            return now >= until
        case .closed:
            return false
        }
    }

    public var failureCount: Int {
        consecutiveFailures
    }

    private func expireOpenIfNeeded(now: TimeInterval) {
        if case .open(let until) = state, now >= until {
            state = .halfOpen(probeInFlight: false)
        }
    }
}
