import AppKit
import CoreGraphics
import Foundation
import GlobalTranslatorCore

public enum ScreenshotWindowDetector {
    private static let ignoredOwnerNames: Set<String> = [
        "Window Server",
        "Dock",
        "Wallpaper"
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
        primaryDisplayFrame: CGRect
    ) -> [ScreenshotWindowCandidate] {
        var candidates: [ScreenshotWindowCandidate] = []
        candidates.reserveCapacity(windows.count)

        for info in windows {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID != excludingPID,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer == 0,
                  let windowID = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else {
                continue
            }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }
            if let ownerName = info[kCGWindowOwnerName as String] as? String,
               ignoredOwnerNames.contains(ownerName) {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let quartzBounds = CGRect(dictionaryRepresentation: boundsDict),
                  quartzBounds.width >= 40,
                  quartzBounds.height >= 40 else {
                continue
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
}
