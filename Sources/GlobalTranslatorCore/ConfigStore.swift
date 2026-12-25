import Darwin
import Foundation

public enum ConfigStoreError: Error, Equatable, Sendable {
    case invalidData
    case encodingFailure
    case writeFailure
}

public actor ConfigStore {
    private static let maximumConfigBytes = 4 * 1_048_576

    public let url: URL
    public nonisolated var corruptBackupURL: URL {
        url.appendingPathExtension("corrupt")
    }

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(url: URL) {
        self.url = url
        let configuredEncoder = JSONEncoder()
        configuredEncoder.outputFormatting = [.sortedKeys]
        encoder = configuredEncoder
        decoder = JSONDecoder()
    }

    public func load() throws -> AppConfiguration {
        var fileStat = stat()
        if Darwin.lstat(url.path, &fileStat) != 0 {
            if errno == ENOENT {
                return AppConfiguration()
            }
            throw ConfigStoreError.invalidData
        }
        guard (fileStat.st_mode & S_IFMT) == S_IFREG else {
            throw ConfigStoreError.invalidData
        }
        let rawData = try readRegularFile(at: url)
        do {
            return try decoder.decode(AppConfiguration.self, from: rawData)
        } catch {
            try? writeAtomically(rawData, to: corruptBackupURL)
            throw ConfigStoreError.invalidData
        }
    }

    public func save(_ configuration: AppConfiguration) throws {
        let data: Data
        do {
            data = try encoder.encode(configuration)
        } catch {
            throw ConfigStoreError.encodingFailure
        }
        try writeAtomically(data, to: url)
    }

    private func readRegularFile(at targetURL: URL) throws -> Data {
        let fd = Darwin.open(targetURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw ConfigStoreError.invalidData
        }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              Int(st.st_size) <= Self.maximumConfigBytes else {
            throw ConfigStoreError.invalidData
        }
        let expectedSize = Int(st.st_size)
        guard expectedSize > 0 else {
            return Data()
        }
        var data = Data(count: expectedSize)
        var totalRead = 0
        let ok = data.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            while totalRead < expectedSize {
                let count = Darwin.read(fd, base.advanced(by: totalRead), expectedSize - totalRead)
                if count > 0 {
                    totalRead += count
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard ok else {
            throw ConfigStoreError.invalidData
        }
        if totalRead < expectedSize {
            data.removeSubrange(totalRead..<expectedSize)
        }
        return data
    }

    private func writeAtomically(_ data: Data, to targetURL: URL) throws {
        let parent = targetURL.deletingLastPathComponent()
        try ensureSecureParentDirectory(parent)
        try ensureNotSymlinkOrNonRegular(at: targetURL.path)

        let tmpName = ".\(targetURL.lastPathComponent).tmp.\(UUID().uuidString)"
        let tmpURL = parent.appendingPathComponent(tmpName, isDirectory: false)
        let fd = Darwin.open(
            tmpURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else {
            throw ConfigStoreError.writeFailure
        }
        var renamed = false
        defer {
            _ = Darwin.close(fd)
            if !renamed {
                _ = Darwin.unlink(tmpURL.path)
            }
        }
        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
            throw ConfigStoreError.writeFailure
        }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let count = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if count > 0 {
                    written += count
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    throw ConfigStoreError.writeFailure
                }
            }
        }
        guard Darwin.fsync(fd) == 0 else {
            throw ConfigStoreError.writeFailure
        }
        try ensureNotSymlinkOrNonRegular(at: targetURL.path)
        guard Darwin.rename(tmpURL.path, targetURL.path) == 0 else {
            throw ConfigStoreError.writeFailure
        }
        renamed = true
    }

    private func ensureSecureParentDirectory(_ parent: URL) throws {
        var st = stat()
        if Darwin.lstat(parent.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == Darwin.geteuid() else {
                throw ConfigStoreError.writeFailure
            }
            if (st.st_mode & 0o777) != 0o700 {
                guard Darwin.chmod(parent.path, mode_t(0o700)) == 0 else {
                    throw ConfigStoreError.writeFailure
                }
            }
            return
        }
        guard errno == ENOENT else {
            throw ConfigStoreError.writeFailure
        }
        try ensureNoNonSystemSymlinkAncestors(for: parent)
        do {
            try FileManager.default.createDirectory(
                at: parent,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        } catch {
            throw ConfigStoreError.writeFailure
        }
        var createdStat = stat()
        guard Darwin.lstat(parent.path, &createdStat) == 0,
              (createdStat.st_mode & S_IFMT) == S_IFDIR,
              createdStat.st_uid == Darwin.geteuid(),
              Darwin.chmod(parent.path, mode_t(0o700)) == 0 else {
            throw ConfigStoreError.writeFailure
        }
    }

    private func ensureNoNonSystemSymlinkAncestors(for directory: URL) throws {
        let components = directory.standardizedFileURL.pathComponents
        var current = ""
        for component in components {
            if component == "/" {
                current = "/"
                continue
            }
            current = current == "/" ? "/" + component : current + "/" + component
            var st = stat()
            if Darwin.lstat(current, &st) != 0 {
                if errno == ENOENT {
                    return
                }
                throw ConfigStoreError.writeFailure
            }
            let type = st.st_mode & S_IFMT
            if type == S_IFLNK {
                let allowedSystemRootSymlink = st.st_uid == 0
                    && (current == "/var" || current == "/tmp" || current == "/etc")
                if !allowedSystemRootSymlink {
                    throw ConfigStoreError.writeFailure
                }
            } else if type != S_IFDIR {
                throw ConfigStoreError.writeFailure
            }
        }
    }

    private func ensureNotSymlinkOrNonRegular(at path: String) throws {
        var st = stat()
        if Darwin.lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                throw ConfigStoreError.writeFailure
            }
        } else if errno != ENOENT {
            throw ConfigStoreError.writeFailure
        }
    }
}
