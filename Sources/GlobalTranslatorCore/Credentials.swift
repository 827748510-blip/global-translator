import Darwin
import Foundation
import os
import Security

public protocol CredentialStoring: Sendable {
    func save(apiKey: String) throws
    func read() throws -> String?
    func delete() throws
    func invalidateCache()
}

public extension CredentialStoring {
    func save(_ apiKey: String) throws {
        try save(apiKey: apiKey)
    }

    func invalidateCache() {}
}

public enum CredentialStoreError: Error, Equatable, Sendable {
    case keychainFailure(status: OSStatus)
    case invalidValue
}

/// DeepSeek keys are opaque ASCII tokens. Normalizing here prevents accidental
/// leading/trailing whitespace and rejects header-breaking control characters
/// before the value can reach a Keychain item or an Authorization header.
public enum DeepSeekAPIKeyValidator {
    public static let maximumLength = 4_096

    public static func normalized(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              value.count <= maximumLength,
              value.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
            throw CredentialStoreError.invalidValue
        }
        return value
    }
}

protocol KeychainBackend: Sendable {
    func add(_ query: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?)
    func delete(_ query: [String: Any]) -> OSStatus
}

private struct SystemKeychainBackend: KeychainBackend {
    func add(_ query: [String: Any]) -> OSStatus {
        SecItemAdd(query as CFDictionary, nil)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

private final class ZeroizingSecretBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [UInt8]())
    let cachedAt: TimeInterval

    init(secret: String, cachedAt: TimeInterval) {
        self.cachedAt = cachedAt
        let utf8 = Array(secret.utf8)
        lock.withLock { $0 = utf8 }
    }

    var byteCount: Int {
        lock.withLock { $0.count }
    }

    func copyString() -> String? {
        lock.withLock { bytes in
            guard !bytes.isEmpty else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    func zeroize() {
        lock.withLock { bytes in
            guard !bytes.isEmpty else { return }
            bytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress, raw.count > 0 else { return }
                _ = Darwin.memset_s(base, raw.count, 0, raw.count)
            }
            bytes.removeAll(keepingCapacity: false)
        }
    }

    deinit {
        zeroize()
    }
}

public struct MacOSKeychainStore: CredentialStoring, Sendable {
    public static let defaultService = "com.maodashu.global-translator.deepseek"
    public static let defaultAccount = "default"

    private struct CacheKey: Hashable, Sendable {
        let service: String
        let account: String
    }

    private struct CacheState: Sendable {
        var keys: [CacheKey: ZeroizingSecretBox] = [:]
        var missingCheckedAt: [CacheKey: TimeInterval] = [:]
        var dataProtectionUnavailable = false
    }

    private static let cache = OSAllocatedUnfairLock(initialState: CacheState())
    private static let missingCacheTTL: TimeInterval = 2.0
    static let presentCacheTTL: TimeInterval = 300.0

    public let service: String
    public let account: String
    private let backend: any KeychainBackend
    private let now: @Sendable () -> TimeInterval
    private let cacheTTL: TimeInterval
    private let useSharedProcessCache: Bool

    public init(
        service: String = MacOSKeychainStore.defaultService,
        account: String = MacOSKeychainStore.defaultAccount
    ) {
        self.service = service
        self.account = account
        self.backend = SystemKeychainBackend()
        self.now = { ProcessInfo.processInfo.systemUptime }
        self.cacheTTL = Self.presentCacheTTL
        self.useSharedProcessCache = true
    }

    init(
        service: String,
        account: String,
        backend: any KeychainBackend,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        cacheTTL: TimeInterval = MacOSKeychainStore.presentCacheTTL
    ) {
        self.service = service
        self.account = account
        self.backend = backend
        self.now = now
        self.cacheTTL = cacheTTL
        self.useSharedProcessCache = false
    }

    private var cacheKey: CacheKey {
        CacheKey(service: service, account: account)
    }

    var cachedByteCountForTesting: Int {
        Self.cache.withLock { $0.keys[cacheKey]?.byteCount ?? 0 }
    }

    public func invalidateCache() {
        let key = cacheKey
        let removed = Self.cache.withLock { state -> ZeroizingSecretBox? in
            state.missingCheckedAt.removeValue(forKey: key)
            return state.keys.removeValue(forKey: key)
        }
        removed?.zeroize()
    }

    public func save(apiKey: String) throws {
        let normalized = try DeepSeekAPIKeyValidator.normalized(apiKey)
        guard var data = normalized.data(using: .utf8) else {
            throw CredentialStoreError.invalidValue
        }
        defer { Self.wipeData(&data) }

        let dpUnavailable = useSharedProcessCache && Self.cache.withLock { $0.dataProtectionUnavailable }
        if !dpUnavailable {
            do {
                try write(data, useDataProtection: true)
                // Best-effort cleanup of any legacy login-keychain entry so a stale
                // secret never lingers across the two stores after a DP write.
                _ = backend.delete(baseQuery(useDataProtection: false))
                storeCachedSecret(normalized)
                return
            } catch let error as CredentialStoreError {
                guard case .keychainFailure(let status) = error,
                      isDataProtectionUnavailable(status) else {
                    throw error
                }
                if useSharedProcessCache {
                    Self.cache.withLock { $0.dataProtectionUnavailable = true }
                }
            }
        }
        // Only fall back to the login keychain when the process lacks the
        // data-protection entitlement (e.g. local ad-hoc builds); surface
        // other keychain failures directly instead of silently downgrading.
        try write(data, useDataProtection: false)
        let deleteStatus = backend.delete(baseQuery(useDataProtection: true))
        guard deleteStatus == errSecSuccess
            || deleteStatus == errSecItemNotFound
            || isDataProtectionUnavailable(deleteStatus) else {
            throw CredentialStoreError.keychainFailure(status: deleteStatus)
        }
        storeCachedSecret(normalized)
    }

    public func read() throws -> String? {
        let key = cacheKey
        let timestamp = now()
        let (cachedResult, expiredBox, initialDPUnavailable) = Self.cache.withLock {
            state -> (String??, ZeroizingSecretBox?, Bool) in
            let dpFlag = useSharedProcessCache ? state.dataProtectionUnavailable : false
            if let box = state.keys[key] {
                if timestamp - box.cachedAt < cacheTTL, let value = box.copyString() {
                    return (.some(value), nil, dpFlag)
                }
                let removed = state.keys.removeValue(forKey: key)
                return (.none, removed, dpFlag)
            }
            if let missingAt = state.missingCheckedAt[key], timestamp - missingAt < Self.missingCacheTTL {
                return (.some(nil), nil, dpFlag)
            }
            return (.none, nil, dpFlag)
        }
        expiredBox?.zeroize()
        if let cached = cachedResult {
            return cached
        }

        var dataProtectionError: Error?
        var dpUnavailable = initialDPUnavailable
        if !dpUnavailable {
            do {
                if let value = try copyMatching(useDataProtection: true) {
                    storeCachedSecret(value)
                    return value
                }
            } catch let error as CredentialStoreError {
                if case .keychainFailure(let status) = error, isDataProtectionUnavailable(status) {
                    dpUnavailable = true
                    if useSharedProcessCache {
                        Self.cache.withLock { $0.dataProtectionUnavailable = true }
                    }
                } else {
                    dataProtectionError = error
                }
            } catch {
                dataProtectionError = error
            }
        }
        // Self-signed builds cannot read the data-protection keychain. Older
        // builds stored the secret in the file-based login keychain.
        do {
            guard let legacy = try copyMatching(useDataProtection: false) else {
                if let dataProtectionError { throw dataProtectionError }
                let missingAt = now()
                let removed = Self.cache.withLock { state -> ZeroizingSecretBox? in
                    state.missingCheckedAt[key] = missingAt
                    return state.keys.removeValue(forKey: key)
                }
                removed?.zeroize()
                return nil
            }
            if !dpUnavailable {
                migrateLegacyItemToDataProtection(legacy)
            }
            storeCachedSecret(legacy)
            return legacy
        } catch let fallbackError {
            if let dataProtectionError { throw dataProtectionError }
            throw fallbackError
        }
    }

    public func delete() throws {
        // Always zeroize the in-memory read buffer on delete even if a Keychain call fails.
        let removedOnEntry = Self.cache.withLock { state -> ZeroizingSecretBox? in
            state.keys.removeValue(forKey: cacheKey)
        }
        removedOnEntry?.zeroize()

        let dpUnavailable = useSharedProcessCache && Self.cache.withLock { $0.dataProtectionUnavailable }
        let dataProtectionStatus: OSStatus
        if dpUnavailable {
            dataProtectionStatus = errSecMissingEntitlement
        } else {
            dataProtectionStatus = backend.delete(baseQuery(useDataProtection: true))
            if isDataProtectionUnavailable(dataProtectionStatus), useSharedProcessCache {
                Self.cache.withLock { $0.dataProtectionUnavailable = true }
            }
        }
        let legacyStatus = backend.delete(baseQuery(useDataProtection: false))
        let dataProtectionOK = dataProtectionStatus == errSecSuccess
            || dataProtectionStatus == errSecItemNotFound
            || isDataProtectionUnavailable(dataProtectionStatus)
        let legacyOK = legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound
        guard dataProtectionOK && legacyOK else {
            let status = dataProtectionOK ? legacyStatus : dataProtectionStatus
            throw CredentialStoreError.keychainFailure(status: status)
        }
        let missingAt = now()
        let removedAfter = Self.cache.withLock { state -> ZeroizingSecretBox? in
            state.missingCheckedAt[cacheKey] = missingAt
            return state.keys.removeValue(forKey: cacheKey)
        }
        removedAfter?.zeroize()
    }

    private func storeCachedSecret(_ secret: String) {
        let box = ZeroizingSecretBox(secret: secret, cachedAt: now())
        let previous = Self.cache.withLock { state -> ZeroizingSecretBox? in
            state.missingCheckedAt.removeValue(forKey: cacheKey)
            return state.keys.updateValue(box, forKey: cacheKey)
        }
        previous?.zeroize()
    }

    private static func wipeData(_ data: inout Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            _ = Darwin.memset_s(base, raw.count, 0, raw.count)
        }
        data.removeAll(keepingCapacity: false)
    }

    private func isDataProtectionUnavailable(_ status: OSStatus) -> Bool {
        status == errSecMissingEntitlement
    }

    /// Data-protection keychain is preferred when the app has the required
    /// entitlement. The same app can then read without a login-keychain ACL
    /// prompt. Login-keychain writes remain the compatibility fallback.
    private func baseQuery(useDataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if useDataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
            query[kSecAttrSynchronizable as String] = false
        }
        return query
    }

    private func write(_ data: Data, useDataProtection: Bool) throws {
        let query = baseQuery(useDataProtection: useDataProtection)
        var valueAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        if !useDataProtection {
            valueAttributes[kSecAttrSynchronizable as String] = false
        }
        let updateStatus = backend.update(query, attributes: valueAttributes)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            // File-based keychain items can reject an accessibility-attribute
            // update; rotate the secret while still keeping synchronizable=false.
            if !useDataProtection {
                let retryWithSync = backend.update(
                    query,
                    attributes: [
                        kSecValueData as String: data,
                        kSecAttrSynchronizable as String: false
                    ]
                )
                if retryWithSync == errSecSuccess { return }
                let retryValueOnly = backend.update(
                    query,
                    attributes: [kSecValueData as String: data]
                )
                if retryValueOnly == errSecSuccess { return }
            }
            throw CredentialStoreError.keychainFailure(status: updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        if !useDataProtection {
            addQuery[kSecAttrSynchronizable as String] = false
        }
        var addStatus = backend.add(addQuery)
        if addStatus == errSecDuplicateItem, !useDataProtection {
            // The existing login-keychain item may predate the explicit
            // synchronizable attribute; update it by service/account while
            // enforcing non-synchronizable storage.
            let legacyQuery = baseQuery(useDataProtection: false)
            let retryWithSync = backend.update(
                legacyQuery,
                attributes: [
                    kSecValueData as String: data,
                    kSecAttrSynchronizable as String: false
                ]
            )
            if retryWithSync == errSecSuccess { return }
            let retry = backend.update(
                legacyQuery,
                attributes: [kSecValueData as String: data]
            )
            if retry == errSecSuccess { return }
        }
        if addStatus != errSecSuccess, !useDataProtection {
            // Older macOS versions reject accessibility on file-based items.
            addQuery.removeValue(forKey: kSecAttrAccessible as String)
            addStatus = backend.add(addQuery)
        }
        guard addStatus == errSecSuccess else {
            throw CredentialStoreError.keychainFailure(status: addStatus)
        }
    }

    private func copyMatching(useDataProtection: Bool) throws -> String? {
        var query = baseQuery(useDataProtection: useDataProtection)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let result = backend.copyMatching(query)
        if result.status == errSecItemNotFound {
            return nil
        }
        guard result.status == errSecSuccess else {
            throw CredentialStoreError.keychainFailure(status: result.status)
        }
        guard var data = result.data else {
            throw CredentialStoreError.invalidValue
        }
        defer { Self.wipeData(&data) }
        guard let value = String(data: data, encoding: .utf8) else {
            throw CredentialStoreError.invalidValue
        }
        return try DeepSeekAPIKeyValidator.normalized(value)
    }

    private func migrateLegacyItemToDataProtection(_ apiKey: String) {
        guard var data = apiKey.data(using: .utf8) else { return }
        defer { Self.wipeData(&data) }
        do {
            // Direct DP write: a fallback login-keychain write here would make
            // the subsequent delete remove the only usable copy.
            try write(data, useDataProtection: true)
            _ = backend.delete(baseQuery(useDataProtection: false))
        } catch {
            // Leave the legacy item in place; the caller still has the secret.
        }
    }
}
