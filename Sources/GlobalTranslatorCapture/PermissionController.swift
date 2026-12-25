import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os

public protocol PermissionControlling: Sendable {
    var snapshot: PermissionSnapshot { get }
    var privacyURLs: [URL] { get }
    var isFocusedElementSecureTextField: Bool { get }
    func requestAccessibilityPermission() -> Bool
    func requestScreenCapturePermission() -> Bool
    func setProtectionStateObserver(_ observer: (@Sendable (PermissionSnapshot) -> Void)?)
}

public extension PermissionControlling {
    var isFocusedElementSecureTextField: Bool { false }
    func setProtectionStateObserver(_ observer: (@Sendable (PermissionSnapshot) -> Void)?) {}
}

public final class SystemPermissionController: PermissionControlling, @unchecked Sendable {
    private struct CacheState: Sendable {
        var accessibilityTrusted = false
        var screenCaptureAuthorized = false
        var permissionCheckedAt: TimeInterval = -.infinity
        var sessionLocked = false
        var lockCheckedAt: TimeInterval = -.infinity
        var protectionObserver: (@Sendable (PermissionSnapshot) -> Void)?
    }

    private static let focusedElementTimeoutSeconds: Float = 0.15
    private static let secureFieldIdentifiers: Set<String> = [
        "AXSecureTextField",
        "AXPasswordField"
    ]

    private let snapshotProvider: (@Sendable () -> PermissionSnapshot)?
    private let focusedSecureFieldProvider: (@Sendable () -> Bool)?
    private let cache = OSAllocatedUnfairLock(initialState: CacheState())
    private let observerQueue = DispatchQueue(label: "global-translator.permission-protection")
    private let ttl: TimeInterval = 1.0
    private var observerTokens: [NSObjectProtocol] = []

    public let privacyURLs: [URL]

    public convenience init(snapshotProvider: (@Sendable () -> PermissionSnapshot)? = nil) {
        self.init(snapshotProvider: snapshotProvider, focusedSecureFieldProvider: nil)
    }

    init(
        snapshotProvider: (@Sendable () -> PermissionSnapshot)?,
        focusedSecureFieldProvider: (@Sendable () -> Bool)?
    ) {
        self.snapshotProvider = snapshotProvider
        self.focusedSecureFieldProvider = focusedSecureFieldProvider
        privacyURLs = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ].compactMap(URL.init(string:))

        if snapshotProvider == nil {
            let workspaceCenter = NSWorkspace.shared.notificationCenter
            let appCenter = NotificationCenter.default
            let distributedCenter = DistributedNotificationCenter.default()

            observerTokens.append(appCenter.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.invalidatePermissionCache()
            })
            observerTokens.append(distributedCenter.addObserver(
                forName: NSNotification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.setSessionLocked(true)
            })
            observerTokens.append(distributedCenter.addObserver(
                forName: NSNotification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.setSessionLocked(false)
            })
            observerTokens.append(workspaceCenter.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.setSessionLocked(true)
            })
            observerTokens.append(workspaceCenter.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.setSessionLocked(false)
            })
        }
    }

    deinit {
        let appCenter = NotificationCenter.default
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let distributedCenter = DistributedNotificationCenter.default()
        for token in observerTokens {
            appCenter.removeObserver(token)
            workspaceCenter.removeObserver(token)
            distributedCenter.removeObserver(token)
        }
    }

    public func setProtectionStateObserver(_ observer: (@Sendable (PermissionSnapshot) -> Void)?) {
        cache.withLock { state in
            state.protectionObserver = observer
        }
    }

    public var isFocusedElementSecureTextField: Bool {
        if let focusedSecureFieldProvider {
            return focusedSecureFieldProvider()
        }
        if snapshotProvider != nil {
            return false
        }
        return Self.queryFocusedElementIsSecureTextField()
    }

    public var snapshot: PermissionSnapshot {
        if let snapshotProvider {
            let base = snapshotProvider()
            if let focusedSecureFieldProvider {
                let secure = base.secureInputEnabled || focusedSecureFieldProvider()
                if secure != base.secureInputEnabled {
                    return PermissionSnapshot(
                        accessibilityTrusted: base.accessibilityTrusted,
                        screenCaptureAuthorized: base.screenCaptureAuthorized,
                        secureInputEnabled: secure,
                        sessionLocked: base.sessionLocked
                    )
                }
            }
            return base
        }
        let now = ProcessInfo.processInfo.systemUptime
        let cached = cache.withLock { state -> (ax: Bool?, sc: Bool?, locked: Bool?) in
            let permValid = (now - state.permissionCheckedAt) < ttl
            let lockValid = (now - state.lockCheckedAt) < ttl
            return (
                permValid ? state.accessibilityTrusted : nil,
                permValid ? state.screenCaptureAuthorized : nil,
                lockValid ? state.sessionLocked : nil
            )
        }
        let ax = cached.ax ?? AXIsProcessTrusted()
        let sc = cached.sc ?? CGPreflightScreenCaptureAccess()
        let locked = cached.locked ?? Self.isSessionLocked()
        if cached.ax == nil || cached.sc == nil || cached.locked == nil {
            cache.withLock { state in
                if cached.ax == nil || cached.sc == nil {
                    state.accessibilityTrusted = ax
                    state.screenCaptureAuthorized = sc
                    state.permissionCheckedAt = now
                }
                if cached.locked == nil {
                    state.sessionLocked = locked
                    state.lockCheckedAt = now
                }
            }
        }
        // Always check secure input and focused secure text field live with zero caching.
        let secureInput = IsSecureEventInputEnabled() || isFocusedElementSecureTextField
        return PermissionSnapshot(
            accessibilityTrusted: ax,
            screenCaptureAuthorized: sc,
            secureInputEnabled: secureInput,
            sessionLocked: locked
        )
    }

    public func requestAccessibilityPermission() -> Bool {
        let granted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        invalidatePermissionCache()
        return granted
    }

    public func requestScreenCapturePermission() -> Bool {
        let granted = CGRequestScreenCaptureAccess()
        invalidatePermissionCache()
        return granted
    }

    private func invalidatePermissionCache() {
        cache.withLock { state in
            state.permissionCheckedAt = -.infinity
        }
    }

    func setSessionLocked(_ locked: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let observer = cache.withLock { state -> (@Sendable (PermissionSnapshot) -> Void)? in
            state.sessionLocked = locked
            state.lockCheckedAt = now
            return state.protectionObserver
        }
        guard let observer else { return }
        let currentSnapshot = snapshotForLockTransition(locked)
        observerQueue.async {
            observer(currentSnapshot)
        }
    }

    private func snapshotForLockTransition(_ locked: Bool) -> PermissionSnapshot {
        if let snapshotProvider {
            let base = snapshotProvider()
            let secure = base.secureInputEnabled || (focusedSecureFieldProvider?() ?? false)
            return PermissionSnapshot(
                accessibilityTrusted: base.accessibilityTrusted,
                screenCaptureAuthorized: base.screenCaptureAuthorized,
                secureInputEnabled: secure,
                sessionLocked: locked
            )
        }
        let current = snapshot
        if current.sessionLocked == locked {
            return current
        }
        return PermissionSnapshot(
            accessibilityTrusted: current.accessibilityTrusted,
            screenCaptureAuthorized: current.screenCaptureAuthorized,
            secureInputEnabled: current.secureInputEnabled,
            sessionLocked: locked
        )
    }

    static func isSecureTextField(role: String?, subrole: String?) -> Bool {
        if let role, secureFieldIdentifiers.contains(role) {
            return true
        }
        if let subrole, secureFieldIdentifiers.contains(subrole) {
            return true
        }
        return false
    }

    private static func queryFocusedElementIsSecureTextField() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, focusedElementTimeoutSeconds)
        var focusedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        ) == .success,
              let focusedValue,
              CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else {
            return false
        }
        let element = unsafeDowncast(focusedValue, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, focusedElementTimeoutSeconds)
        var roleValue: CFTypeRef?
        let role: String? = AXUIElementCopyAttributeValue(
            element,
            kAXRoleAttribute as CFString,
            &roleValue
        ) == .success ? (roleValue as? String) : nil
        var subroleValue: CFTypeRef?
        let subrole: String? = AXUIElementCopyAttributeValue(
            element,
            kAXSubroleAttribute as CFString,
            &subroleValue
        ) == .success ? (subroleValue as? String) : nil
        return isSecureTextField(role: role, subrole: subrole)
    }

    private static func isSessionLocked() -> Bool {
        guard let dictionary = CGSessionCopyCurrentDictionary() as NSDictionary? else {
            return false
        }
        return dictionary["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}
