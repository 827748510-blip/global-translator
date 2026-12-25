import AppKit
import Carbon.HIToolbox
import Foundation
import GlobalTranslatorCore
import os

@MainActor
public protocol HotkeyRegistering: AnyObject {
    func register(id: UInt32, shortcut: KeyboardShortcutSpec, handler: @escaping () -> Void) throws
    func unregister(id: UInt32)
    func unregisterAll()
}

@MainActor
public final class NullHotkeyRegistrar: HotkeyRegistering {
    public init() {}
    public func register(id: UInt32, shortcut: KeyboardShortcutSpec, handler: @escaping () -> Void) throws {}
    public func unregister(id: UInt32) {}
    public func unregisterAll() {}
}

@MainActor
public final class RecordingHotkeyRegistrar: HotkeyRegistering {
    public private(set) var registered: [UInt32: KeyboardShortcutSpec] = [:]
    public private(set) var unregisterAllCount = 0
    public var errorToThrow: HotkeyRegistrationError?
    private var handlers: [UInt32: () -> Void] = [:]

    public init() {}

    public func register(id: UInt32, shortcut: KeyboardShortcutSpec, handler: @escaping () -> Void) throws {
        if let errorToThrow { throw errorToThrow }
        guard shortcut.isValid else { throw HotkeyRegistrationError.invalid }
        registered[id] = shortcut
        handlers[id] = handler
    }

    public func unregister(id: UInt32) {
        registered.removeValue(forKey: id)
        handlers.removeValue(forKey: id)
    }

    public func unregisterAll() {
        unregisterAllCount += 1
        registered.removeAll()
        handlers.removeAll()
    }

    public func fire(_ id: UInt32) {
        handlers[id]?()
    }
}

private struct SendableCarbonRef<Ref>: @unchecked Sendable {
    let value: Ref
}

/// Lifetime bridge between Carbon's C callback `userData` and the `@MainActor`
/// `CarbonHotkeyRegistrar`. Retained while the Carbon event handler is
/// installed and released only after `RemoveEventHandler` executes on the main
/// thread, preventing dangling-pointer dereferences even if the registrar is
/// deallocated without calling `unregisterAll()`.
private final class CarbonHotkeyBridge: @unchecked Sendable {
    private struct Storage: @unchecked Sendable {
        weak var registrar: CarbonHotkeyRegistrar?
        var hotKeys: [UInt32: SendableCarbonRef<EventHotKeyRef>] = [:]
        var handlerRef: SendableCarbonRef<EventHandlerRef>?
        var retainedCallbackContext: SendableCarbonRef<Unmanaged<CarbonHotkeyBridge>>?
        var invalidated = false
    }

    private let state = OSAllocatedUnfairLock(initialState: Storage())

    func attach(_ registrar: CarbonHotkeyRegistrar) {
        state.withLock { current in
            current.registrar = registrar
            current.invalidated = false
        }
    }

    func activeRegistrar() -> CarbonHotkeyRegistrar? {
        state.withLock { current in
            current.invalidated ? nil : current.registrar
        }
    }

    func hasHandler() -> Bool {
        state.withLock { $0.handlerRef != nil }
    }

    func storeHandler(ref: EventHandlerRef, retainedContext: Unmanaged<CarbonHotkeyBridge>) {
        let boxedRef = SendableCarbonRef(value: ref)
        let boxedContext = SendableCarbonRef(value: retainedContext)
        state.withLock { current in
            current.handlerRef = boxedRef
            current.retainedCallbackContext = boxedContext
        }
    }

    func setHotKey(_ ref: EventHotKeyRef, for id: UInt32) {
        let boxed = SendableCarbonRef(value: ref)
        let previous = state.withLock { current -> SendableCarbonRef<EventHotKeyRef>? in
            let old = current.hotKeys[id]
            current.hotKeys[id] = boxed
            return old
        }
        if let previous {
            UnregisterEventHotKey(previous.value)
        }
    }

    func removeHotKey(for id: UInt32) {
        let existing = state.withLock { current in
            current.hotKeys.removeValue(forKey: id)
        }
        if let existing {
            UnregisterEventHotKey(existing.value)
        }
    }

    func unregisterAll(permanently: Bool) {
        let (keys, handler, retainedContext) = state.withLock {
            current -> ([SendableCarbonRef<EventHotKeyRef>], SendableCarbonRef<EventHandlerRef>?, SendableCarbonRef<Unmanaged<CarbonHotkeyBridge>>?) in
            let removedKeys = Array(current.hotKeys.values)
            current.hotKeys.removeAll()
            let removedHandler = current.handlerRef
            current.handlerRef = nil
            let removedContext = current.retainedCallbackContext
            current.retainedCallbackContext = nil
            if permanently {
                current.invalidated = true
                current.registrar = nil
            }
            return (removedKeys, removedHandler, removedContext)
        }
        guard !keys.isEmpty || handler != nil || retainedContext != nil else { return }
        let teardown: @Sendable () -> Void = {
            for key in keys {
                UnregisterEventHotKey(key.value)
            }
            if let handler {
                RemoveEventHandler(handler.value)
            }
            retainedContext?.value.release()
        }
        if Thread.isMainThread {
            teardown()
        } else {
            DispatchQueue.main.async(execute: teardown)
        }
    }
}

/// Carbon hotkeys live on the main actor. `CarbonHotkeyBridge` guarantees all
/// Carbon handles and the event callback context are safely torn down even if
/// `deinit` runs without an explicit `unregisterAll()`.
@MainActor
public final class CarbonHotkeyRegistrar: HotkeyRegistering {
    private var handlers: [UInt32: () -> Void] = [:]
    private let bridge = CarbonHotkeyBridge()

    public init() {
        bridge.attach(self)
    }

    deinit {
        bridge.unregisterAll(permanently: true)
    }

    public func register(id: UInt32, shortcut: KeyboardShortcutSpec, handler: @escaping () -> Void) throws {
        guard shortcut.isValid else { throw HotkeyRegistrationError.invalid }
        unregister(id: id)
        installHandlerIfNeeded()
        var hotKeyRef: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(
            UInt32(shortcut.keyCode),
            shortcut.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status == OSStatus(-9878) {
            throw HotkeyRegistrationError.alreadyInUse
        }
        guard status == noErr, let hotKeyRef else {
            throw HotkeyRegistrationError.failed
        }
        bridge.setHotKey(hotKeyRef, for: id)
        handlers[id] = handler
    }

    public func unregister(id: UInt32) {
        bridge.removeHotKey(for: id)
        handlers.removeValue(forKey: id)
    }

    public func unregisterAll() {
        handlers.removeAll()
        bridge.unregisterAll(permanently: false)
    }

    nonisolated func handle(id: UInt32) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.invoke(id)
            }
        }
    }

    private func invoke(_ id: UInt32) {
        handlers[id]?()
    }

    private func installHandlerIfNeeded() {
        guard !bridge.hasHandler() else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let retained = Unmanaged.passRetained(bridge)
        var ref: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            globalTranslatorHotkeyHandler,
            1,
            &eventType,
            retained.toOpaque(),
            &ref
        )
        if status == noErr, let ref {
            bridge.storeHandler(ref: ref, retainedContext: retained)
        } else {
            retained.release()
        }
    }

    private static let signature: OSType = 0x47545354
}

private func globalTranslatorHotkeyHandler(
    _: EventHandlerCallRef?,
    event: EventRef?,
    userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(-9874) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr else { return status }
    let bridge = Unmanaged<CarbonHotkeyBridge>.fromOpaque(userData).takeUnretainedValue()
    guard let registrar = bridge.activeRegistrar() else { return noErr }
    registrar.handle(id: hotKeyID.id)
    return noErr
}

extension KeyboardShortcutSpec {
    public init(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) {
        self.init(
            keyCode: keyCode,
            control: modifierFlags.contains(.control),
            option: modifierFlags.contains(.option),
            shift: modifierFlags.contains(.shift),
            command: modifierFlags.contains(.command)
        )
    }
}
