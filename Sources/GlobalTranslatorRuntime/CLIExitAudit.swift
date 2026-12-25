import Darwin
import Foundation

/// Records every CLI termination to a fixed, always-writable location.
///
/// A process that dies before it can log anything leaves no trace, and a process
/// that exits with an unexpected code leaves a misleading one. Appending the code
/// together with the launchd context turns both cases into evidence:
///
/// - **No audit line at all** → the failure happened before `main` ran, so it
///   belongs to spawn/Gatekeeper/TCC, not to this program.
/// - **Audit line present** → the exit code, arguments and job context are on
///   record, so it can be attributed instead of guessed at.
///
/// The path is deliberately fixed at the user log directory: a mis-parsed
/// `--runtime-root` must not be able to move the audit trail somewhere unreadable.
public enum CLIExitAudit {
    public static let defaultMaximumBytes = 1_048_576
    public static let defaultBackupCount = 3

    private static let writeLock = NSLock()

    public static func auditURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("GlobalTranslator", isDirectory: true)
            .appendingPathComponent("cli.log", isDirectory: false)
    }

    public static func recordExit(
        _ code: Int32,
        arguments: [String],
        paths: RuntimePaths? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date(),
        maximumBytes: Int = CLIExitAudit.defaultMaximumBytes,
        backupCount: Int = CLIExitAudit.defaultBackupCount
    ) {
        let managed = RuntimeManager.isManagedByLaunchd(environment: environment)
        let redactedCommand = RuntimeRedactor.redact(arguments.joined(separator: " "))
        var fields: [String: Any] = [
            "event": "cli_exit",
            "code": Int(code),
            "command": truncated(redactedCommand),
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "managedByLaunchd": managed,
            "timestamp": ISO8601DateFormatter().string(from: now)
        ]
        if let root = paths?.rootDirectory.path {
            fields["runtimeRoot"] = RuntimeRedactor.redact(root)
        }
        // Only record the label when it really identifies a job: launchd also
        // sets "0" as a placeholder, which says nothing about supervision.
        if managed, let service = environment["XPC_SERVICE_NAME"] {
            fields["xpcServiceName"] = truncated(RuntimeRedactor.redact(service))
        }
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }

        let url = auditURL(homeDirectory: homeDirectory)
        let line = Data((text + "\n").utf8)
        let effectiveMaxBytes = max(1, maximumBytes)
        let effectiveBackupCount = min(max(backupCount, 0), 3)

        writeLock.withLock {
            appendSecurely(
                line: line,
                to: url,
                maximumBytes: effectiveMaxBytes,
                backupCount: effectiveBackupCount
            )
        }
        // A job's stderr goes to StandardErrorPath, giving a second copy that
        // survives a read-only or full log directory. Nothing is echoed for
        // ordinary shell use, where it would pollute the caller's terminal.
        if managed {
            FileHandle.standardError.write(line)
        }
    }

    private static func appendSecurely(
        line: Data,
        to url: URL,
        maximumBytes: Int,
        backupCount: Int
    ) {
        let directory = url.deletingLastPathComponent()
        guard ensureSecureDirectory(directory) else { return }

        var existingStat = stat()
        if Darwin.lstat(url.path, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFREG else {
                return
            }
            if Int(existingStat.st_size) + line.count > maximumBytes {
                rotateLocked(url: url, backupCount: backupCount)
            }
        } else if errno != ENOENT {
            return
        }

        let fd = Darwin.open(
            url.path,
            O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }

        var fdStat = stat()
        guard Darwin.fstat(fd, &fdStat) == 0,
              (fdStat.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))

        line.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }

    private static func ensureSecureDirectory(_ directory: URL) -> Bool {
        var dirStat = stat()
        if Darwin.lstat(directory.path, &dirStat) == 0 {
            guard (dirStat.st_mode & S_IFMT) == S_IFDIR,
                  dirStat.st_uid == Darwin.geteuid() else {
                return false
            }
            _ = Darwin.chmod(directory.path, mode_t(0o700))
            return true
        }
        guard errno == ENOENT else { return false }
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        } catch {
            return false
        }
        var createdStat = stat()
        guard Darwin.lstat(directory.path, &createdStat) == 0,
              (createdStat.st_mode & S_IFMT) == S_IFDIR,
              createdStat.st_uid == Darwin.geteuid() else {
            return false
        }
        _ = Darwin.chmod(directory.path, mode_t(0o700))
        return true
    }

    private static func rotateLocked(url: URL, backupCount: Int) {
        if backupCount > 0 {
            for index in stride(from: backupCount, through: 1, by: -1) {
                let destination = backupURL(for: url, index: index)
                let source = index == 1 ? url : backupURL(for: url, index: index - 1)
                var destStat = stat()
                if Darwin.lstat(destination.path, &destStat) == 0 {
                    guard (destStat.st_mode & S_IFMT) == S_IFREG else {
                        return
                    }
                    _ = Darwin.unlink(destination.path)
                }
                var srcStat = stat()
                if Darwin.lstat(source.path, &srcStat) == 0 {
                    guard (srcStat.st_mode & S_IFMT) == S_IFREG else {
                        return
                    }
                    if Darwin.rename(source.path, destination.path) == 0 {
                        _ = Darwin.chmod(destination.path, mode_t(0o600))
                    }
                }
            }
        } else {
            var currentStat = stat()
            if Darwin.lstat(url.path, &currentStat) == 0,
               (currentStat.st_mode & S_IFMT) == S_IFREG {
                _ = Darwin.unlink(url.path)
            }
        }
    }

    private static func backupURL(for url: URL, index: Int) -> URL {
        url.appendingPathExtension(String(index))
    }

    private static func truncated(_ value: String, limit: Int = 200) -> String {
        value.count <= limit ? value : String(value.prefix(limit))
    }
}
