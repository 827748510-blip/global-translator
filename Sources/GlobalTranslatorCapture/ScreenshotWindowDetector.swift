import AppKit
import CoreGraphics
import Foundation
import GlobalTranslatorCore

public enum ScreenshotWindowDetector {
    private static let ignoredOwnerNames: Set<String> = [
        "Window Server",
        "Dock",
        "程序坞",
        "Wallpaper",
        "墙纸",
        "Notification Center",
        "通知中心",
        "Control Center",
        "控制中心"
    ]

    private static let ignoredBundleIdentifiers: Set<String> = [
        "com.apple.dock",
        "com.apple.notificationcenterui",
        "com.apple.WindowManager",
        "com.apple.wallpaper.agent",
        "com.apple.screencaptureui"
    ]

    public static func onScreenWindows(
        excludingPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        primaryDisplayFrame: CGRect?
    ) -> [ScreenshotWindowCandidate] {
        guard let primaryDisplayFrame,
              let windows = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID
              ) as? [[String: Any]] else {
            return []
        }
        return parseWindowList(
            windows,
            excludingPID: excludingPID,
            primaryDisplayFrame: primaryDisplayFrame
        )
    }

    public static func parseWindowList(
        _ windows: [[String: Any]],
        excludingPID: Int32,
        primaryDisplayFrame: CGRect,
        bundleIdentifierForPID: (Int32) -> String? = { pid in
            NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
    ) -> [ScreenshotWindowCandidate] {
        var candidates: [ScreenshotWindowCandidate] = []
        candidates.reserveCapacity(windows.count)
        var bundleIDByPID: [Int32: String?] = [:]

        for info in windows {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID != excludingPID,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  isCapturableWindowLayer(layer),
                  let windowID = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else {
                continue
            }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }
            if let ownerName = info[kCGWindowOwnerName as String] as? String,
               ignoredOwnerNames.contains(ownerName) {
                continue
            }
            let bundleID: String?
            if let cached = bundleIDByPID[ownerPID] {
                bundleID = cached
            } else {
                let resolved = bundleIdentifierForPID(ownerPID)
                bundleIDByPID[ownerPID] = resolved
                bundleID = resolved
            }
            if let bundleID,
               ignoredBundleIdentifiers.contains(bundleID) {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let quartzBounds = CGRect(dictionaryRepresentation: boundsDict),
                  quartzBounds.width >= 40,
                  quartzBounds.height >= 40 else {
                continue
            }
            if layer > 0,
               quartzBounds.width >= primaryDisplayFrame.width * 0.98,
               quartzBounds.height >= primaryDisplayFrame.height * 0.98 {
                let windowName = (info[kCGWindowName as String] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if windowName.isEmpty {
                    continue
                }
            }
            let appKitFrame = CoordinateConverter.quartzTopLeftFrameToAppKitGlobal(
                quartzBounds,
                primaryDisplayFrame: primaryDisplayFrame
            )
            candidates.append(
                ScreenshotWindowCandidate(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    frame: appKitFrame
                )
            )
        }
        return candidates
    }

    private static func isCapturableWindowLayer(_ layer: Int) -> Bool {
        // 0: normal window, 3: floating/extension popup, 8: modal dialog,
        // 19: utility, 25: status popover, 101: dropdown/context menu.
        // Exclude Dock (20), Notification Center host (23), menu bar (24), and desktop widgets (<0).
        layer >= 0 && layer <= 101 && layer != 20 && layer != 23 && layer != 24
    }
}
