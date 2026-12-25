import AppKit
import CoreGraphics
import Foundation
import os
import ScreenCaptureKit

public struct FrozenDisplaySnapshot: @unchecked Sendable {
    public let displayID: CGDirectDisplayID
    public let screenFrame: CGRect
    public let scale: CGFloat
    public let image: CGImage

    public init(
        displayID: CGDirectDisplayID,
        screenFrame: CGRect,
        scale: CGFloat,
        image: CGImage
    ) {
        self.displayID = displayID
        self.screenFrame = screenFrame
        self.scale = scale
        self.image = image
    }
}

public enum RegionCaptureFallback {
    /// Crops only when ScreenCaptureKit returned a full-display buffer for a
    /// smaller `sourceRect`. Pixel vs point sizes must not be mixed (Retina).
    static func croppedIfFullDisplay(
        _ image: CGImage,
        selection: CGRect,
        screenFrame: CGRect,
        scale: CGFloat
    ) -> CGImage {
        let imageSize = CGSize(width: image.width, height: image.height)
        guard RegionCaptureGeometry.looksLikeFullDisplayBuffer(
            imageSize: imageSize,
            selection: selection,
            screenFrame: screenFrame,
            scale: scale
        ) else { return image }
        let crop = RegionCaptureGeometry.imageCropRect(
            selection: selection,
            screenFrame: screenFrame,
            imageSize: imageSize
        )
        return CGImageUtilities.crop(image, rectInLowerLeftPixels: crop) ?? image
    }

    public static func cropFromFrozenDisplays(
        _ snapshots: [FrozenDisplaySnapshot],
        rect: CGRect
    ) -> CGImage? {
        guard ScreenshotTranslateSupport.isUsableRegion(rect), !snapshots.isEmpty else {
            return nil
        }
        let midpoint = CGPoint(x: rect.midX, y: rect.midY)
        let owning = snapshots.first(where: { $0.screenFrame.contains(midpoint) })
            ?? snapshots.max(by: { lhs, rhs in
                let lInt = lhs.screenFrame.intersection(rect)
                let rInt = rhs.screenFrame.intersection(rect)
                let lArea = (lInt.isNull || lInt.isEmpty) ? 0 : lInt.width * lInt.height
                let rArea = (rInt.isNull || rInt.isEmpty) ? 0 : rInt.width * rInt.height
                return lArea < rArea
            })
        guard let owning else { return nil }
        let intersection = owning.screenFrame.intersection(rect)
        guard !intersection.isNull, !intersection.isEmpty else { return nil }
        let imageSize = CGSize(width: owning.image.width, height: owning.image.height)
        let crop = RegionCaptureGeometry.imageCropRect(
            selection: rect,
            screenFrame: owning.screenFrame,
            imageSize: imageSize
        )
        guard !crop.isNull, !crop.isEmpty, crop.width >= 1, crop.height >= 1 else {
            return nil
        }
        return CGImageUtilities.crop(owning.image, rectInLowerLeftPixels: crop)
    }
}

public protocol RegionScreenCapturing: Sendable {
    func prewarm() async
    func capture(rect: CGRect) async throws -> CGImage
    func captureFrozenDisplays() async throws -> [FrozenDisplaySnapshot]
}

public extension RegionScreenCapturing {
    func prewarm() async {}
    func captureFrozenDisplays() async throws -> [FrozenDisplaySnapshot] { [] }
}

public struct NullRegionCapturer: RegionScreenCapturing {
    public init() {}
    public func capture(rect: CGRect) async throws -> CGImage {
        throw CaptureError.captureFailed
    }
}

@available(macOS 14.0, *)
public final class ScreenCaptureKitRegionCapturer: RegionScreenCapturing, @unchecked Sendable {
    private struct SendableDisplay: @unchecked Sendable {
        let value: SCDisplay
    }

    private struct SendableRunningApplication: @unchecked Sendable {
        let value: SCRunningApplication
    }

    private struct DisplayCacheState: Sendable {
        var displaysByID: [CGDirectDisplayID: SendableDisplay] = [:]
        var ownApplication: SendableRunningApplication?
        var refreshedAt: TimeInterval = -.infinity
    }

    private struct DisplayTarget: Sendable {
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let scale: CGFloat
    }

    private static let displayCacheTTLSeconds: TimeInterval = 30.0

    public let maximumDimension: Int
    private let permissions: any PermissionControlling
    private let displayCacheLock = OSAllocatedUnfairLock(initialState: DisplayCacheState())

    public init(
        maximumDimension: Int = 4_096,
        permissions: any PermissionControlling = SystemPermissionController()
    ) {
        self.maximumDimension = min(max(maximumDimension, 1), 8_192)
        self.permissions = permissions
    }

    public func prewarm() async {
        guard permissions.snapshot.screenCaptureAuthorized else { return }
        let hasFreshCache = displayCacheLock.withLock { state in
            !state.displaysByID.isEmpty
                && ProcessInfo.processInfo.systemUptime - state.refreshedAt <= Self.displayCacheTTLSeconds
        }
        if hasFreshCache { return }
        do {
            _ = try await refreshDisplayMap()
        } catch {
            // Best-effort warmup during user drag; capture() surfaces any real errors.
            _ = error
        }
    }

    public func captureFrozenDisplays() async throws -> [FrozenDisplaySnapshot] {
        try permissions.snapshot.validateCapture(source: .visionOCR)
        let targets: [DisplayTarget] = await MainActor.run {
            NSScreen.screens.map { screen in
                DisplayTarget(
                    displayID: Self.displayID(of: screen),
                    frame: screen.frame,
                    scale: max(screen.backingScaleFactor, 1)
                )
            }
        }
        guard !targets.isEmpty else { return [] }

        let now = ProcessInfo.processInfo.systemUptime
        let initialCache = displayCacheLock.withLock { state -> (displays: [CGDirectDisplayID: SendableDisplay], ownApp: SendableRunningApplication?, isFresh: Bool) in
            let isFresh = !state.displaysByID.isEmpty && (now - state.refreshedAt <= Self.displayCacheTTLSeconds)
            return (state.displaysByID, state.ownApplication, isFresh)
        }

        let hasAllTargets = initialCache.isFresh && targets.allSatisfy { initialCache.displays[$0.displayID] != nil }
        let usedCache = hasAllTargets
        let displayMap: [CGDirectDisplayID: SendableDisplay]
        let ownApp: SendableRunningApplication?
        if hasAllTargets {
            displayMap = initialCache.displays
            ownApp = initialCache.ownApp
        } else {
            let refreshed = try await refreshDisplayMap()
            displayMap = refreshed.displays
            ownApp = refreshed.ownApp
        }

        let snapshots: [FrozenDisplaySnapshot]
        do {
            snapshots = try await captureSnapshots(
                for: targets,
                displayMap: displayMap,
                ownApplication: ownApp
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch CaptureError.protected(let reason) {
            throw CaptureError.protected(reason)
        } catch {
            guard usedCache else { throw error }
            invalidateDisplayCache()
            let refreshed = try await refreshDisplayMap()
            snapshots = try await captureSnapshots(
                for: targets,
                displayMap: refreshed.displays,
                ownApplication: refreshed.ownApp
            )
        }
        try permissions.snapshot.validateCapture(source: .visionOCR)
        return snapshots
    }

    private func captureSnapshots(
        for targets: [DisplayTarget],
        displayMap: [CGDirectDisplayID: SendableDisplay],
        ownApplication: SendableRunningApplication?
    ) async throws -> [FrozenDisplaySnapshot] {
        let maxFrozenDimension = max(maximumDimension, 6_144)
        return try await withThrowingTaskGroup(of: FrozenDisplaySnapshot.self) { group in
            for target in targets {
                guard let displayBox = displayMap[target.displayID] else {
                    throw CaptureError.captureFailed
                }
                group.addTask { [self] in
                    let pixelSize = CGSize(
                        width: max(1, Int((target.frame.width * target.scale).rounded())),
                        height: max(1, Int((target.frame.height * target.scale).rounded()))
                    )
                    let targetSize = ScreenCaptureKitWindowCapturer.outputSize(
                        for: pixelSize,
                        maximumDimension: maxFrozenDimension
                    )
                    let image = try await self.captureFromDisplay(
                        displayBox.value,
                        excludingOwnApplication: ownApplication?.value,
                        sourceRect: CGRect(origin: .zero, size: target.frame.size),
                        targetSize: targetSize
                    )
                    return FrozenDisplaySnapshot(
                        displayID: target.displayID,
                        screenFrame: target.frame,
                        scale: target.scale,
                        image: image
                    )
                }
            }
            var collected: [FrozenDisplaySnapshot] = []
            collected.reserveCapacity(targets.count)
            for try await snapshot in group {
                collected.append(snapshot)
            }
            return collected
        }
    }

    public func capture(rect: CGRect) async throws -> CGImage {
        try permissions.snapshot.validateCapture(source: .visionOCR)
        guard ScreenshotTranslateSupport.isUsableRegion(rect) else {
            throw CaptureError.invalidWindow
        }
        guard let target = await owningDisplayTarget(for: rect) else {
            throw CaptureError.captureFailed
        }
        let displayID = target.displayID
        let sourceRect = RegionCaptureGeometry.displayLocalSourceRect(
            selection: rect,
            screenFrame: target.frame
        )
        guard ScreenshotTranslateSupport.isUsableRegion(sourceRect) else {
            throw CaptureError.invalidWindow
        }
        let scale = target.scale
        let outputWidth = max(1, Int((sourceRect.width * scale).rounded()))
        let outputHeight = max(1, Int((sourceRect.height * scale).rounded()))
        let targetSize = ScreenCaptureKitWindowCapturer.outputSize(
            for: CGSize(width: outputWidth, height: outputHeight),
            maximumDimension: maximumDimension
        )

        let cached = cachedCaptureState(for: displayID)
        let usedCache = cached.display != nil
        let displayBox: SendableDisplay
        let ownApp: SendableRunningApplication?
        if let cachedDisplay = cached.display {
            displayBox = cachedDisplay
            ownApp = cached.ownApp
        } else {
            let refreshed = try await refreshDisplayMap()
            guard let refreshedDisplay = refreshed.displays[displayID] else {
                throw CaptureError.captureFailed
            }
            displayBox = refreshedDisplay
            ownApp = refreshed.ownApp
        }

        let image: CGImage
        do {
            image = try await captureFromDisplay(
                displayBox.value,
                excludingOwnApplication: ownApp?.value,
                sourceRect: sourceRect,
                targetSize: targetSize
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch CaptureError.protected(let reason) {
            throw CaptureError.protected(reason)
        } catch {
            guard usedCache else { throw error }
            invalidateDisplayCache()
            let refreshed = try await refreshDisplayMap()
            guard let refreshedDisplay = refreshed.displays[displayID] else {
                throw CaptureError.captureFailed
            }
            image = try await captureFromDisplay(
                refreshedDisplay.value,
                excludingOwnApplication: refreshed.ownApp?.value,
                sourceRect: sourceRect,
                targetSize: targetSize
            )
        }
        try permissions.snapshot.validateCapture(source: .visionOCR)
        return RegionCaptureFallback.croppedIfFullDisplay(
            image,
            selection: rect,
            screenFrame: target.frame,
            scale: scale
        )
    }

    private func captureFromDisplay(
        _ display: SCDisplay,
        excludingOwnApplication ownApplication: SCRunningApplication?,
        sourceRect: CGRect,
        targetSize: CGSize
    ) async throws -> CGImage {
        let filter: SCContentFilter
        if let ownApplication {
            filter = SCContentFilter(display: display, excludingApplications: [ownApplication], exceptingWindows: [])
        } else {
            filter = SCContentFilter(display: display, excludingWindows: [])
        }
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = sourceRect
        configuration.width = Int(targetSize.width)
        configuration.height = Int(targetSize.height)
        configuration.showsCursor = false
        configuration.capturesAudio = false
        try permissions.snapshot.validateCapture(source: .visionOCR)
        return try await captureImage(filter: filter, configuration: configuration)
    }

    private func cachedCaptureState(for displayID: CGDirectDisplayID) -> (display: SendableDisplay?, ownApp: SendableRunningApplication?) {
        let now = ProcessInfo.processInfo.systemUptime
        return displayCacheLock.withLock { state in
            guard !state.displaysByID.isEmpty,
                  now - state.refreshedAt <= Self.displayCacheTTLSeconds else {
                return (nil, nil)
            }
            return (state.displaysByID[displayID], state.ownApplication)
        }
    }

    private func invalidateDisplayCache() {
        displayCacheLock.withLock { state in
            state = DisplayCacheState()
        }
    }

    private func refreshDisplayMap() async throws -> (displays: [CGDirectDisplayID: SendableDisplay], ownApp: SendableRunningApplication?) {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.captureFailed
        }
        var map: [CGDirectDisplayID: SendableDisplay] = [:]
        map.reserveCapacity(content.displays.count)
        for display in content.displays {
            map[display.displayID] = SendableDisplay(value: display)
        }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let ownApp = content.applications
            .first { $0.processID == currentPID }
            .map(SendableRunningApplication.init(value:))
        let frozenMap = map
        let now = ProcessInfo.processInfo.systemUptime
        displayCacheLock.withLock { state in
            state = DisplayCacheState(displaysByID: frozenMap, ownApplication: ownApp, refreshedAt: now)
        }
        return (frozenMap, ownApp)
    }

    public static func displayID(of screen: NSScreen) -> CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (screen.deviceDescription[key] as? CGDirectDisplayID) ?? 0
    }

    private func owningDisplayTarget(for rect: CGRect) async -> DisplayTarget? {
        await MainActor.run {
            let screens = NSScreen.screens
            let chosen: NSScreen?
            if let containing = screens.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }) {
                chosen = containing
            } else {
                chosen = screens.max(by: { lhs, rhs in
                    let lInt = lhs.frame.intersection(rect)
                    let rInt = rhs.frame.intersection(rect)
                    let lArea = (lInt.isNull || lInt.isEmpty) ? 0 : lInt.width * lInt.height
                    let rArea = (rInt.isNull || rInt.isEmpty) ? 0 : rInt.width * rInt.height
                    return lArea < rArea
                })
            }
            guard let chosen else { return nil }
            return DisplayTarget(
                displayID: Self.displayID(of: chosen),
                frame: chosen.frame,
                scale: max(chosen.backingScaleFactor, 1)
            )
        }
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
