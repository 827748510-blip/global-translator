import AppKit
import CoreGraphics
import Foundation
import os
import ScreenCaptureKit

struct SendableCGImageBox: @unchecked Sendable {
    let image: CGImage
}

/// Bounds callback-based ScreenCaptureKit screenshot APIs with cancellation and
/// timeout protection so a dropped system callback cannot leak continuations.
enum ScreenshotCaptureTimeout {
    static let defaultTimeoutSeconds: TimeInterval = 5.0

    private struct GateState<T: Sendable>: Sendable {
        var continuation: CheckedContinuation<T, Error>?
        var timer: Task<Void, Never>?
        var finished = false
    }

    static func runWithTimeout<T: Sendable>(
        timeoutSeconds: TimeInterval = defaultTimeoutSeconds,
        operation: @escaping (@escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        let gate = OSAllocatedUnfairLock(initialState: GateState<T>())
        let finish: @Sendable (Result<T, Error>) -> Void = { result in
            let (cont, timer) = gate.withLock { state -> (CheckedContinuation<T, Error>?, Task<Void, Never>?) in
                guard !state.finished else { return (nil, nil) }
                state.finished = true
                let continuation = state.continuation
                let activeTimer = state.timer
                state.continuation = nil
                state.timer = nil
                return (continuation, activeTimer)
            }
            timer?.cancel()
            cont?.resume(with: result)
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let shouldStart = gate.withLock { state -> Bool in
                    if state.finished { return false }
                    state.continuation = continuation
                    return true
                }
                guard shouldStart else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let timer = Task {
                    do {
                        try await Task.sleep(for: .seconds(max(timeoutSeconds, 0.05)))
                    } catch {
                        return
                    }
                    finish(.failure(CaptureError.captureFailed))
                }
                let attached = gate.withLock { state -> Bool in
                    guard !state.finished else { return false }
                    state.timer = timer
                    return true
                }
                if !attached {
                    timer.cancel()
                    return
                }
                operation(finish)
            }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
    }
}

public protocol ScreenCaptureProviding: Sendable {
    func capture(window: ActiveWindowDescriptor) async throws -> CGImage
}

@available(macOS 14.0, *)
public final class ScreenCaptureKitWindowCapturer: ScreenCaptureProviding, @unchecked Sendable {
    public let maximumDimension: Int

    public init(maximumDimension: Int = 2_048) {
        self.maximumDimension = min(max(maximumDimension, 1), 2_048)
    }

    public static func outputSize(for size: CGSize, maximumDimension: Int) -> CGSize {
        guard size.width > 0, size.height > 0 else { return .zero }
        let maximum = CGFloat(max(maximumDimension, 1))
        let scale = min(1, maximum / max(size.width, size.height))
        return CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded())
        )
    }

    public static func matches(
        candidateProcessID: Int32,
        candidateWindowID: CGWindowID?,
        candidateFrame: CGRect,
        descriptor: ActiveWindowDescriptor,
        primaryDisplayFrame: CGRect
    ) -> Bool {
        guard candidateProcessID == descriptor.pid else { return false }
        if let expectedWindowID = descriptor.windowID {
            guard candidateWindowID == expectedWindowID else { return false }
        }
        let appKitFrame = CoordinateConverter.quartzTopLeftFrameToAppKitGlobal(
            candidateFrame,
            primaryDisplayFrame: primaryDisplayFrame
        )
        let delta = abs(appKitFrame.minX - descriptor.frame.minX) +
            abs(appKitFrame.minY - descriptor.frame.minY) +
            abs(appKitFrame.width - descriptor.frame.width) +
            abs(appKitFrame.height - descriptor.frame.height)
        return delta < 4
    }

    public func capture(window: ActiveWindowDescriptor) async throws -> CGImage {
        guard window.frame.width > 0, window.frame.height > 0 else {
            throw CaptureError.invalidWindow
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.captureFailed
        }
        guard let primaryDisplayFrame = await MainActor.run(body: { NSScreen.screens.first?.frame }),
              let candidate = content.windows.first(where: {
                  Self.matches(
                      candidateProcessID: Int32($0.owningApplication?.processID ?? -1),
                      candidateWindowID: $0.windowID,
                      candidateFrame: $0.frame,
                      descriptor: window,
                      primaryDisplayFrame: primaryDisplayFrame
                  )
              }) else {
            throw CaptureError.unsupported
        }
        let filter = SCContentFilter(desktopIndependentWindow: candidate)
        let configuration = SCStreamConfiguration()
        let output = Self.outputSize(
            for: CGSize(width: window.frame.width, height: window.frame.height),
            maximumDimension: maximumDimension
        )
        configuration.width = Int(output.width)
        configuration.height = Int(output.height)
        configuration.showsCursor = false
        let image = try await captureImage(filter: filter, configuration: configuration)
        return CGImageUtilities.downsample(image, maximumDimension: maximumDimension) ?? image
    }

    private func captureImage(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        let boxed: SendableCGImageBox = try await ScreenshotCaptureTimeout.runWithTimeout { finish in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, _ in
                if let image {
                    finish(.success(SendableCGImageBox(image: image)))
                } else {
                    finish(.failure(CaptureError.captureFailed))
                }
            }
        }
        return boxed.image
    }
}
