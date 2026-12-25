import Darwin
import Foundation
import os
import Security
import Testing
@testable import GlobalTranslatorCore

struct ConfigAndKeychainHardeningTests {
    @Test
    func appConfigurationSchemaVersionEnumToleranceAndVisionFallbackZeroing() throws {
        // Legacy JSON without schemaVersion and with unknown enum raw values + visionFallbackEnabled: true
        let legacyAndFutureJSON = Data(#"""
        {
            "autoTranslateEnabled": true,
            "backend": "futureExperimentalBackend",
            "promptOptimizeMode": "futureOptimizeScene",
            "visionFallbackEnabled": true,
            "localModel": "qwen3:4b"
        }
        """#.utf8)
        let decoded = try JSONDecoder().decode(AppConfiguration.self, from: legacyAndFutureJSON)
        #expect(decoded.schemaVersion == AppConfiguration.currentSchemaVersion)
        #expect(decoded.autoTranslateEnabled == true)
        #expect(decoded.backend == .deepSeekCloud)
        #expect(decoded.promptOptimizeMode == .communicationPolish)
        #expect(decoded.visionFallbackEnabled == false)
        #expect(decoded.localModel == "qwen3:4b")

        // Setter & init force visionFallbackEnabled to false and encode schemaVersion + false
        var mutated = AppConfiguration(visionFallbackEnabled: true)
        #expect(mutated.visionFallbackEnabled == false)
        mutated.visionFallbackEnabled = true
        #expect(mutated.visionFallbackEnabled == false)

        let encoded = try JSONEncoder().encode(mutated)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["schemaVersion"] as? Int == 1)
        #expect(object["visionFallbackEnabled"] as? Bool == false)
    }

    @Test
    func configStoreSavesAtomicallyWith0700Parent0600FileAndRejectsSymlinks() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-cfg-\(UUID().uuidString)", isDirectory: true)
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-cfg-out-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let dir = root.appendingPathComponent("cfgdir", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o755)]
        )
        let configURL = dir.appendingPathComponent("config.json")
        let store = ConfigStore(url: configURL)
        try await store.save(AppConfiguration(autoTranslateEnabled: true, backend: .local, localModel: "m"))

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: configURL.path)
        #expect((dirAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect((fileAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        // Symlinked parent rejected
        let symlinkParent = root.appendingPathComponent("link-dir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkParent, withDestinationURL: outside)
        let badParentStore = ConfigStore(url: symlinkParent.appendingPathComponent("config.json"))
        await #expect(throws: ConfigStoreError.writeFailure) {
            try await badParentStore.save(AppConfiguration())
        }

        // Dangling symlink at target rejected
        let danglingTarget = outside.appendingPathComponent("should-not-exist.json")
        let danglingLink = dir.appendingPathComponent("dangling.json")
        try FileManager.default.createSymbolicLink(at: danglingLink, withDestinationURL: danglingTarget)
        let danglingStore = ConfigStore(url: danglingLink)
        await #expect(throws: ConfigStoreError.writeFailure) {
            try await danglingStore.save(AppConfiguration())
        }
        #expect(!FileManager.default.fileExists(atPath: danglingTarget.path))
    }

    @Test
    func configStoreBacksUpCorruptJSONWith0600PermissionsBeforeThrowing() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-cfg-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let configURL = root.appendingPathComponent("config.json")
        let corruptRaw = Data("{not valid json!!!".utf8)
        try corruptRaw.write(to: configURL)

        let store = ConfigStore(url: configURL)
        await #expect(throws: ConfigStoreError.invalidData) {
            _ = try await store.load()
        }

        let backupURL = store.corruptBackupURL
        #expect(backupURL.lastPathComponent == "config.json.corrupt")
        #expect(try Data(contentsOf: backupURL) == corruptRaw)
        let backupAttrs = try FileManager.default.attributesOfItem(atPath: backupURL.path)
        #expect((backupAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test
    func keychainSaveToDataProtectionCleansUpLegacyLoginItem() throws {
        let backend = FakeKeychainBackend(dpAvailable: true)
        backend.seed(dataProtection: false, value: Data("sk-old-login-key".utf8))
        let service = "com.maodashu.test.dp-cleanup.\(UUID().uuidString)"
        let store = MacOSKeychainStore(service: service, account: "default", backend: backend)
        defer { store.invalidateCache() }

        try store.save(apiKey: "sk-new-dp-key")
        #expect(backend.value(dataProtection: true) == Data("sk-new-dp-key".utf8))
        #expect(backend.value(dataProtection: false) == nil)
        #expect(backend.deleteCount(dataProtection: false) >= 1)
    }

    @Test
    func keychainLoginFallbackUpdateForcesSynchronizableFalse() throws {
        let backend = FakeKeychainBackend(dpAvailable: false)
        backend.seed(dataProtection: false, value: Data("sk-initial-key".utf8))
        let service = "com.maodashu.test.login-sync.\(UUID().uuidString)"
        let store = MacOSKeychainStore(service: service, account: "default", backend: backend)
        defer { store.invalidateCache() }

        try store.save(apiKey: "sk-rotated-key")
        #expect(backend.value(dataProtection: false) == Data("sk-rotated-key".utf8))
        let lastUpdateSyncFlag = backend.lastLoginUpdateSynchronizable
        #expect(lastUpdateSyncFlag == false)
    }

    @Test
    func keychainZeroizesInMemoryBufferOnInvalidateDeleteAndTTLExpiry() throws {
        let clock = OSAllocatedUnfairLock<TimeInterval>(initialState: 100.0)
        let backend = FakeKeychainBackend(dpAvailable: true)
        let service = "com.maodashu.test.zeroize.\(UUID().uuidString)"
        let store = MacOSKeychainStore(
            service: service,
            account: "default",
            backend: backend,
            now: { clock.withLock { $0 } },
            cacheTTL: 60.0
        )
        defer { store.invalidateCache() }

        try store.save(apiKey: "sk-secret-key-123")
        #expect(store.cachedByteCountForTesting > 0)
        #expect(try store.read() == "sk-secret-key-123")
        #expect(backend.copyMatchingCount == 0)

        // Explicit invalidateCache zeroizes buffer
        store.invalidateCache()
        #expect(store.cachedByteCountForTesting == 0)

        // Re-read populates cache from backend
        #expect(try store.read() == "sk-secret-key-123")
        #expect(backend.copyMatchingCount == 1)
        #expect(store.cachedByteCountForTesting > 0)

        // Advancing clock beyond TTL evicts & zeroizes stale cache and re-reads backend
        clock.withLock { $0 += 65.0 }
        backend.seed(dataProtection: true, value: Data("sk-refreshed-key-456".utf8))
        #expect(try store.read() == "sk-refreshed-key-456")
        #expect(backend.copyMatchingCount == 2)

        // Delete removes both stores and zeroizes buffer
        try store.delete()
        #expect(store.cachedByteCountForTesting == 0)
        #expect(backend.value(dataProtection: true) == nil)
        #expect(backend.value(dataProtection: false) == nil)
    }
}

private final class FakeKeychainBackend: KeychainBackend, @unchecked Sendable {
    private struct State: Sendable {
        var dpAvailable: Bool
        var dpValue: Data?
        var loginValue: Data?
        var dpDeleteCount = 0
        var loginDeleteCount = 0
        var copyMatchingCount = 0
        var lastLoginUpdateSynchronizable: Bool?
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(dpAvailable: Bool) {
        lock = OSAllocatedUnfairLock(initialState: State(dpAvailable: dpAvailable))
    }

    func seed(dataProtection: Bool, value: Data?) {
        lock.withLock { state in
            if dataProtection {
                state.dpValue = value
            } else {
                state.loginValue = value
            }
        }
    }

    func value(dataProtection: Bool) -> Data? {
        lock.withLock { dataProtection ? $0.dpValue : $0.loginValue }
    }

    func deleteCount(dataProtection: Bool) -> Int {
        lock.withLock { dataProtection ? $0.dpDeleteCount : $0.loginDeleteCount }
    }

    var copyMatchingCount: Int {
        lock.withLock { $0.copyMatchingCount }
    }

    var lastLoginUpdateSynchronizable: Bool? {
        lock.withLock { $0.lastLoginUpdateSynchronizable }
    }

    private func isDP(_ query: [String: Any]) -> Bool {
        (query[kSecUseDataProtectionKeychain as String] as? Bool) == true
    }

    func add(_ query: [String: Any]) -> OSStatus {
        let dp = isDP(query)
        let data = query[kSecValueData as String] as? Data
        return lock.withLock { state in
            if dp {
                guard state.dpAvailable else { return errSecMissingEntitlement }
                if state.dpValue != nil { return errSecDuplicateItem }
                state.dpValue = data
                return errSecSuccess
            }
            if state.loginValue != nil { return errSecDuplicateItem }
            state.loginValue = data
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        let dp = isDP(query)
        let data = attributes[kSecValueData as String] as? Data
        let syncFlag = attributes[kSecAttrSynchronizable as String] as? Bool
        return lock.withLock { state in
            if dp {
                guard state.dpAvailable else { return errSecMissingEntitlement }
                guard state.dpValue != nil else { return errSecItemNotFound }
                state.dpValue = data
                return errSecSuccess
            }
            guard state.loginValue != nil else { return errSecItemNotFound }
            state.lastLoginUpdateSynchronizable = syncFlag
            state.loginValue = data
            return errSecSuccess
        }
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        let dp = isDP(query)
        return lock.withLock { state in
            state.copyMatchingCount += 1
            if dp {
                guard state.dpAvailable else { return (errSecMissingEntitlement, nil) }
                guard let value = state.dpValue else { return (errSecItemNotFound, nil) }
                return (errSecSuccess, value)
            }
            guard let value = state.loginValue else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, value)
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        let dp = isDP(query)
        return lock.withLock { state in
            if dp {
                state.dpDeleteCount += 1
                guard state.dpAvailable else { return errSecMissingEntitlement }
                guard state.dpValue != nil else { return errSecItemNotFound }
                state.dpValue = nil
                return errSecSuccess
            }
            state.loginDeleteCount += 1
            guard state.loginValue != nil else { return errSecItemNotFound }
            state.loginValue = nil
            return errSecSuccess
        }
    }
}
