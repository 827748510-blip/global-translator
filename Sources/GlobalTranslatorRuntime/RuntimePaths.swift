import Darwin
import Foundation

public struct RuntimePaths: Equatable, Sendable {
    public let rootDirectory: URL
    public let applicationSupportDirectory: URL
    public let configURL: URL
    public let runtimeDirectory: URL
    public let pidURL: URL
    public let socketURL: URL
    public let logsDirectory: URL
    public let logURL: URL
    public let recommendedBinaryURL: URL
    public let usesOverrideRoot: Bool
    public var whisperDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("whisper", isDirectory: true)
    }

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let app = homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("GlobalTranslator", isDirectory: true)
        self.init(appDirectory: app, logsDirectory: homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("GlobalTranslator", isDirectory: true),
            recommendedBinaryURL: homeDirectory
                .appendingPathComponent(".local", isDirectory: true)
                .appendingPathComponent("bin", isDirectory: true)
                .appendingPathComponent("global-translator", isDirectory: false),
            usesOverrideRoot: false)
    }

    public init(root: URL) {
        self.init(appDirectory: root.standardizedFileURL, logsDirectory: root
            .standardizedFileURL
            .appendingPathComponent("logs", isDirectory: true),
            recommendedBinaryURL: root.standardizedFileURL
                .appendingPathComponent("bin", isDirectory: true)
                .appendingPathComponent("global-translator", isDirectory: false),
            usesOverrideRoot: true)
    }

    public init(rootDirectory: URL) {
        self.init(root: rootDirectory)
    }

    public init(validatingRoot root: URL) throws {
        guard root.isFileURL, root.path.hasPrefix("/"),
              !root.pathComponents.contains(".."),
              !root.path.isEmpty else {
            throw RuntimeError.invalidPath
        }
        let normalized = root.standardizedFileURL
        guard normalized.pathComponents.allSatisfy({ $0 != ".." }) else {
            throw RuntimeError.invalidPath
        }
        var rootStat = stat()
        if Darwin.lstat(normalized.path, &rootStat) == 0 {
            if (rootStat.st_mode & S_IFMT) == S_IFLNK {
                throw RuntimeError.invalidPath
            }
            let resolved = normalized.resolvingSymlinksInPath()
            if resolved.path != normalized.path {
                throw RuntimeError.invalidPath
            }
        }
        self.init(root: normalized)
    }

    public static func production(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> RuntimePaths {
        RuntimePaths(homeDirectory: homeDirectory)
    }

    public static func fromEnvironment(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> RuntimePaths {
        guard let rawRoot = environment["GLOBAL_TRANSLATOR_RUNTIME_ROOT"], !rawRoot.isEmpty else {
            return .production()
        }
        guard rawRoot.hasPrefix("/") else {
            throw RuntimeError.invalidPath
        }
        return try RuntimePaths(validatingRoot: URL(fileURLWithPath: rawRoot, isDirectory: true))
    }

    public func prepareDirectories() throws {
        let manager = FileManager.default
        let managedDirectories = [applicationSupportDirectory, runtimeDirectory, logsDirectory]
        do {
            // Check with lstat directly (never fileExists first) so dangling symlinks cannot bypass validation.
            for directory in managedDirectories {
                var st = stat()
                if Darwin.lstat(directory.path, &st) == 0 {
                    guard (st.st_mode & S_IFMT) == S_IFDIR else {
                        throw RuntimeError.invalidPath
                    }
                } else if errno != ENOENT {
                    throw RuntimeError.ioFailure
                }
            }
            for directory in managedDirectories {
                try manager.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: 0o700)]
                )
            }
            for directory in managedDirectories {
                var st = stat()
                guard Darwin.lstat(directory.path, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFDIR else {
                    throw RuntimeError.invalidPath
                }
                try manager.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: directory.path)
            }
            for file in [configURL, pidURL, logURL] {
                var st = stat()
                if Darwin.lstat(file.path, &st) == 0 {
                    guard (st.st_mode & S_IFMT) == S_IFREG else {
                        throw RuntimeError.invalidPath
                    }
                    try manager.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: file.path)
                } else if errno != ENOENT {
                    throw RuntimeError.ioFailure
                }
            }
            var logStat = stat()
            if Darwin.lstat(logURL.path, &logStat) != 0 {
                guard errno == ENOENT else {
                    throw RuntimeError.ioFailure
                }
                let fd = Darwin.open(
                    logURL.path,
                    O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                    mode_t(0o600)
                )
                if fd >= 0 {
                    _ = Darwin.fchmod(fd, mode_t(0o600))
                    _ = Darwin.close(fd)
                } else if errno == EEXIST {
                    var racedStat = stat()
                    guard Darwin.lstat(logURL.path, &racedStat) == 0,
                          (racedStat.st_mode & S_IFMT) == S_IFREG else {
                        throw RuntimeError.invalidPath
                    }
                    try manager.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: logURL.path)
                } else {
                    throw RuntimeError.ioFailure
                }
            }
        } catch let error as RuntimeError {
            throw error
        } catch {
            throw RuntimeError.ioFailure
        }
    }

    public func isContained(_ url: URL) -> Bool {
        let root = rootDirectory.resolvingSymlinksInPath().path
        let candidate = url.resolvingSymlinksInPath().path
        guard candidate == root else {
            return candidate.hasPrefix(root + "/")
        }
        return true
    }

    private init(
        appDirectory: URL,
        logsDirectory: URL,
        recommendedBinaryURL: URL,
        usesOverrideRoot: Bool
    ) {
        let app = appDirectory.standardizedFileURL
        let runtime = app.appendingPathComponent("runtime", isDirectory: true)
        self.rootDirectory = app
        self.applicationSupportDirectory = app
        self.configURL = app.appendingPathComponent("config.json", isDirectory: false)
        self.runtimeDirectory = runtime
        self.pidURL = runtime.appendingPathComponent("global-translator.pid", isDirectory: false)
        self.socketURL = runtime.appendingPathComponent("control.sock", isDirectory: false)
        self.logsDirectory = logsDirectory.standardizedFileURL
        self.logURL = logsDirectory.standardizedFileURL.appendingPathComponent("runtime.log", isDirectory: false)
        self.recommendedBinaryURL = recommendedBinaryURL.standardizedFileURL
        self.usesOverrideRoot = usesOverrideRoot
    }
}
