import Foundation
import os
import Testing
@testable import GlobalTranslatorCapture

struct PermissionProtectionTests {
    @Test
    func defaultProtocolExtensionPreservesMinimalConformers() {
        let stub = MinimalPermissionStub(snapshot: .allGranted)
        #expect(stub.isFocusedElementSecureTextField == false)
        stub.setProtectionStateObserver { _ in }
    }

    @Test
    func secureTextFieldClassificationMatchesAXSecureTextFieldAndAXPasswordField() {
        #expect(SystemPermissionController.isSecureTextField(role: "AXSecureTextField", subrole: nil))
        #expect(SystemPermissionController.isSecureTextField(role: "AXTextField", subrole: "AXSecureTextField"))
        #expect(SystemPermissionController.isSecureTextField(role: "AXPasswordField", subrole: nil))
        #expect(SystemPermissionController.isSecureTextField(role: "AXTextField", subrole: "AXPasswordField"))
        #expect(!SystemPermissionController.isSecureTextField(role: "AXTextField", subrole: "AXSearchField"))
        #expect(!SystemPermissionController.isSecureTextField(role: "AXTextArea", subrole: nil))
        #expect(!SystemPermissionController.isSecureTextField(role: nil, subrole: nil))
    }

    @Test
    func snapshotMergesFocusedSecureTextFieldIntoSecureInputEnabled() {
        let focusedSecure = OSAllocatedUnfairLock(initialState: false)
        let controller = SystemPermissionController(
            snapshotProvider: { .allGranted },
            focusedSecureFieldProvider: { focusedSecure.withLock { $0 } }
        )
        #expect(!controller.isFocusedElementSecureTextField)
        #expect(!controller.snapshot.secureInputEnabled)

        focusedSecure.withLock { $0 = true }
        #expect(controller.isFocusedElementSecureTextField)
        #expect(controller.snapshot.secureInputEnabled)

        focusedSecure.withLock { $0 = false }
        #expect(!controller.isFocusedElementSecureTextField)
        #expect(!controller.snapshot.secureInputEnabled)
    }

    @Test
    func protectionStateObserverFiresAsynchronouslyWithoutDeadlockOnLockTransitions() async throws {
        let observed = OSAllocatedUnfairLock(initialState: [PermissionSnapshot]())
        let controller = SystemPermissionController(
            snapshotProvider: { .allGranted },
            focusedSecureFieldProvider: { false }
        )
        controller.setProtectionStateObserver { snapshot in
            // Re-entering controller.snapshot inside the observer verifies lock-free async dispatch.
            _ = controller.snapshot
            observed.withLock { $0.append(snapshot) }
        }

        controller.setSessionLocked(true)
        controller.setSessionLocked(false)

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if observed.withLock({ $0.count >= 2 }) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapshots = observed.withLock { $0 }
        #expect(snapshots.count == 2)
        #expect(snapshots.first?.sessionLocked == true)
        #expect(snapshots.last?.sessionLocked == false)

        // Clearing the observer stops future callbacks.
        controller.setProtectionStateObserver(nil)
        controller.setSessionLocked(true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(observed.withLock { $0.count } == 2)
    }
}

private struct MinimalPermissionStub: PermissionControlling {
    let snapshot: PermissionSnapshot
    var privacyURLs: [URL] { [] }
    func requestAccessibilityPermission() -> Bool { false }
    func requestScreenCapturePermission() -> Bool { false }
}
