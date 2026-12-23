import Darwin
import Foundation

final class EventLogWriter {
    private static let logDirectoryName = "SkyproTester"
    private static let logFileName = "tester_events.log"

    /// Private per-user log directory: ~/Library/Logs/SkyproTester (created/kept at 0700).
    static var defaultDirectoryPath: String {
        let home: String
        if let envHome = getenv("HOME"), envHome[0] != 0 {
            home = String(cString: envHome)
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser.path
        }
        return (home as NSString).appendingPathComponent("Library/Logs/\(logDirectoryName)")
    }

    static var defaultPath: String {
        (defaultDirectoryPath as NSString).appendingPathComponent(logFileName)
    }

    let path: String
    private let usesDefaultPath: Bool
    private let queue = DispatchQueue(label: "com.skypro.tester.logwriter")

    init(path: String? = nil) {
        if let explicit = path, !explicit.isEmpty {
            self.path = explicit
            self.usesDefaultPath = false
        } else if let env = Self.nonEmptyEnvironmentValue("SKYPRO_E2E_TARGET_LOG") {
            self.path = env
            self.usesDefaultPath = false
        } else if let legacyEnv = Self.nonEmptyEnvironmentValue("SKYDRIVER_E2E_TARGET_LOG") {
            self.path = legacyEnv
            self.usesDefaultPath = false
        } else {
            self.path = Self.defaultPath
            self.usesDefaultPath = true
        }
    }

    private static func nonEmptyEnvironmentValue(_ key: String) -> String? {
        guard let raw = getenv(key) else { return nil }
        let value = String(cString: raw)
        return value.isEmpty ? nil : value
    }

    /// Truncates the log file in place (preserving inode so external readers stay attached).
    func reset() {
        queue.sync {
            let fd = openLogFile(flags: O_WRONLY | O_CREAT | O_TRUNC)
            if fd >= 0 {
                close(fd)
            }
        }
    }

    /// Appends a single newline-terminated UTF-8 line synchronously using POSIX O_APPEND.
    func appendLine(_ line: String) {
        let payload = line + "\n"
        queue.sync {
            writePayload(payload)
        }
    }

    /// Appends a line asynchronously on the serial writer queue (preserving FIFO order with reset)
    /// so high-frequency UI mouse/scroll events never block the main thread.
    func appendLineAsync(_ line: String) {
        let payload = line + "\n"
        queue.async {
            self.writePayload(payload)
        }
    }

    /// Wait for queued writes on orderly shutdown, never on the per-event path.
    func flush() {
        queue.sync {}
    }

    private func writePayload(_ payload: String) {
        let fd = openLogFile(flags: O_WRONLY | O_CREAT | O_APPEND)
        guard fd >= 0 else { return }
        defer { close(fd) }
        payload.utf8CString.withUnsafeBytes { rawBuf in
            let count = max(0, rawBuf.count - 1)
            guard count > 0, let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < count {
                let n = write(fd, base.advanced(by: written), count - written)
                if n <= 0 {
                    if errno == EINTR { continue }
                    break
                }
                written += n
            }
        }
    }

    // MARK: - Private

    /// Opens the log file without following symlinks and always enforces owner-only (0600) mode.
    private func openLogFile(flags: Int32) -> Int32 {
        if usesDefaultPath {
            guard ensureDefaultDirectory() else { return -1 }
        }
        let fd = open(path, flags | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return -1 }
        // Tighten permissions on pre-existing files created with a looser mode.
        var st = stat()
        if fstat(fd, &st) == 0, (st.st_mode & 0o777) != 0o600 {
            _ = fchmod(fd, 0o600)
        }
        return fd
    }

    private func openAndHardenExistingDir(_ dir: String) -> Bool {
        let dfd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dfd >= 0 else { return false }
        defer { close(dfd) }
        var st = stat()
        if fstat(dfd, &st) == 0, (st.st_mode & 0o777) != 0o700 {
            _ = fchmod(dfd, 0o700)
        }
        return true
    }

    private func ensureDefaultDirectory() -> Bool {
        let dir = Self.defaultDirectoryPath
        if openAndHardenExistingDir(dir) {
            return true
        }
        var st = stat()
        if lstat(dir, &st) == 0 {
            // Exists but failed O_DIRECTORY | O_NOFOLLOW (e.g. symlink or regular file) -> refuse.
            return false
        }
        // Create missing parent directories (e.g. ~/Library/Logs) without changing their modes.
        let parent = (dir as NSString).deletingLastPathComponent
        if lstat(parent, &st) != 0 {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        if mkdir(dir, 0o700) == 0 || errno == EEXIST {
            return openAndHardenExistingDir(dir)
        }
        return false
    }
}
