import AppKit
import CryptoKit
import Darwin
import Foundation

// MARK: - Models

struct ReleaseAsset: Equatable, Sendable {
    let version: String
    let tagName: String
    let fileName: String
    let downloadURL: URL
    let releasePageURL: URL
    let expectedSize: Int64
    let expectedSHA256: String?
}

struct DownloadChunk: Equatable, Sendable {
    let index: Int
    let start: Int64
    let end: Int64 // inclusive; -1 means open-ended single stream

    var length: Int64 {
        end >= start ? (end - start + 1) : 0
    }
}

struct UpdateDownloadProgress: Equatable, Sendable {
    let bytesReceived: Int64
    let totalBytes: Int64
    let bytesPerSecond: Double
    let activeThreads: Int

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesReceived) / Double(totalBytes)))
    }
}

enum UpdateDownloadState: Equatable {
    case idle
    case downloading(version: String, progress: UpdateDownloadProgress)
    case verifying(version: String)
    case downloaded(version: String, zipURL: URL, sha256Verified: Bool)
    case installing(version: String)
    case failed(version: String, message: String)

    var isBusy: Bool {
        switch self {
        case .downloading, .verifying, .installing:
            return true
        case .idle, .downloaded, .failed:
            return false
        }
    }

    var showsCard: Bool {
        if case .idle = self { return false }
        return true
    }
}

enum ReleaseUpdateError: LocalizedError, Equatable {
    case invalidURL
    case disallowedRedirect(String)
    case httpError(Int)
    case sizeExceeded
    case fileIO(String)
    case incompleteDownload(expected: Int64, actual: Int64)
    case sha256Mismatch(expected: String, actual: String)
    case extractFailed(String)
    case invalidAppBundle(String)
    case targetNotWritable(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid download URL"
        case .disallowedRedirect(let host):
            return "Blocked untrusted redirect host: \(host)"
        case .httpError(let code):
            return "HTTP \(code)"
        case .sizeExceeded:
            return "Download size exceeds safety limit"
        case .fileIO(let detail):
            return "File write failed: \(detail)"
        case .incompleteDownload(let expected, let actual):
            return "Incomplete download (\(actual)/\(expected) bytes)"
        case .sha256Mismatch:
            return "SHA-256 verification failed"
        case .extractFailed(let detail):
            return "Extract failed: \(detail)"
        case .invalidAppBundle(let detail):
            return "Invalid app bundle: \(detail)"
        case .targetNotWritable(let path):
            return "Cannot write to \(path)"
        }
    }
}

enum InstallActionOutcome: Equatable {
    case relaunching
    case revealInFinder(zipURL: URL)
}

// MARK: - GitHub Payload Decoders

private struct GitHubReleasePayload: Decodable {
    let tag_name: String
    let html_url: String?
    let assets: [GitHubReleaseAsset]?
}

private struct GitHubReleaseAsset: Decodable {
    let name: String
    let size: Int64
    let digest: String?
    let browser_download_url: String
}

// MARK: - Multi-Threaded Release Updater

enum ReleaseUpdater {
    static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/tu95/Skypro/releases/latest")!
    static let releasesFallbackURL = URL(string: "https://github.com/tu95/Skypro/releases/latest")!

    static let defaultWorkerCount = 6
    static let defaultMinChunkBytes: Int64 = 256 * 1024 // 256 KiB
    static let maxAllowedDownloadBytes: Int64 = 256 * 1024 * 1024 // 256 MiB hard safety cap

    // MARK: URL & Digest Validation

    static func isAllowedReleasePageURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else {
            return false
        }
        let path = url.path
        return path.hasPrefix("/tu95/Skypro/") && !path.contains("..")
    }

    static func isAllowedAssetDownloadURL(_ url: URL, allowLoopback: Bool = false) -> Bool {
        if allowLoopback, isLoopbackURL(url) { return true }
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else {
            return false
        }
        let path = url.path
        return path.hasPrefix("/tu95/Skypro/releases/download/") && !path.contains("..")
    }

    static func isAllowedRedirectURL(_ url: URL, allowLoopback: Bool = false) -> Bool {
        if allowLoopback, isLoopbackURL(url) { return true }
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if host == "github.com" {
            let path = url.path
            return path.hasPrefix("/tu95/Skypro/") && !path.contains("..")
        }
        return host == "githubusercontent.com" || host.hasSuffix(".githubusercontent.com")
    }

    private static func isLoopbackURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    static func parseSHA256Digest(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.lowercased().hasPrefix("sha256:") else {
            return nil
        }
        let hex = String(raw.dropFirst("sha256:".count)).lowercased()
        guard hex.count == 64,
              hex.unicodeScalars.allSatisfy({
                  ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f")
              }) else {
            return nil
        }
        return hex
    }

    static func parseReleaseJSON(_ data: Data, currentVersion: String) throws -> ReleaseAsset? {
        let payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        guard AppVersion.isNewer(payload.tag_name, than: currentVersion) else {
            return nil
        }
        let remoteNorm = AppVersion.normalized(payload.tag_name)
        let pageURL: URL
        if let raw = payload.html_url,
           let parsed = URL(string: raw),
           isAllowedReleasePageURL(parsed) {
            pageURL = parsed
        } else {
            pageURL = releasesFallbackURL
        }

        let preferredName = "Skypro-\(payload.tag_name)-macOS-arm64.zip"
        let assets = payload.assets ?? []
        let chosen = assets.first(where: { $0.name == preferredName })
            ?? assets.first(where: { $0.name.hasPrefix("Skypro-") && $0.name.hasSuffix("-macOS-arm64.zip") })

        guard let asset = chosen,
              let dlURL = URL(string: asset.browser_download_url),
              isAllowedAssetDownloadURL(dlURL),
              asset.size > 0,
              asset.size <= maxAllowedDownloadBytes else {
            return ReleaseAsset(
                version: remoteNorm,
                tagName: payload.tag_name,
                fileName: preferredName,
                downloadURL: pageURL,
                releasePageURL: pageURL,
                expectedSize: 0,
                expectedSHA256: nil
            )
        }

        return ReleaseAsset(
            version: remoteNorm,
            tagName: payload.tag_name,
            fileName: asset.name,
            downloadURL: dlURL,
            releasePageURL: pageURL,
            expectedSize: asset.size,
            expectedSHA256: parseSHA256Digest(asset.digest)
        )
    }

    // MARK: Chunk Planner

    static func planChunks(
        totalBytes: Int64,
        maxWorkers: Int = defaultWorkerCount,
        minChunkBytes: Int64 = defaultMinChunkBytes,
        supportsRanges: Bool
    ) -> [DownloadChunk] {
        guard totalBytes > 0 else {
            return [DownloadChunk(index: 0, start: 0, end: -1)]
        }
        let clampedMin = max(Int64(1), minChunkBytes)
        let clampedWorkers = max(1, maxWorkers)
        if !supportsRanges || clampedWorkers == 1 || totalBytes < clampedMin * 2 {
            return [DownloadChunk(index: 0, start: 0, end: totalBytes - 1)]
        }

        let workerCount = Int(min(Int64(clampedWorkers), max(1, totalBytes / clampedMin)))
        if workerCount <= 1 {
            return [DownloadChunk(index: 0, start: 0, end: totalBytes - 1)]
        }

        let baseSize = totalBytes / Int64(workerCount)
        let remainder = totalBytes % Int64(workerCount)
        var chunks: [DownloadChunk] = []
        chunks.reserveCapacity(workerCount)

        var cursor: Int64 = 0
        for idx in 0..<workerCount {
            let len = baseSize + (Int64(idx) < remainder ? 1 : 0)
            let end = cursor + len - 1
            chunks.append(DownloadChunk(index: idx, start: cursor, end: end))
            cursor = end + 1
        }
        return chunks
    }

    // MARK: SHA-256 Streaming Verification

    static func computeFileSHA256(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Multi-Threaded Download Engine

    struct ProbeMetadata: Sendable {
        let resolvedURL: URL
        let totalBytes: Int64
        let supportsRanges: Bool
        let etag: String?
    }

    private enum InternalChunkError: Error {
        case rangeNotSupported
        case retryable(Error)
        case fatal(Error)
    }

    static func downloadAsset(
        _ asset: ReleaseAsset,
        destinationDirectory: URL? = nil,
        maxWorkers: Int = defaultWorkerCount,
        minChunkBytes: Int64 = defaultMinChunkBytes,
        allowLoopback: Bool = false,
        onProgress: @escaping @Sendable (UpdateDownloadProgress) -> Void,
        onVerifying: @escaping @Sendable () -> Void
    ) async throws -> (zipURL: URL, sha256Verified: Bool) {
        guard isAllowedAssetDownloadURL(asset.downloadURL, allowLoopback: allowLoopback) else {
            throw ReleaseUpdateError.invalidURL
        }

        let probe = try await probeDownloadEndpoint(
            url: asset.downloadURL,
            fallbackSize: asset.expectedSize,
            allowLoopback: allowLoopback
        )
        try Task.checkCancellation()

        if probe.totalBytes > maxAllowedDownloadBytes {
            throw ReleaseUpdateError.sizeExceeded
        }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SkyproUpdate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stagingDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let safeFileName = sanitizeFileName(asset.fileName, fallback: "Skypro-\(asset.tagName)-macOS-arm64.zip")
        let stagingZip = stagingDir.appendingPathComponent(safeFileName)

        let fd = open(stagingZip.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw ReleaseUpdateError.fileIO("open errno=\(errno)")
        }
        var fdClosed = false
        func closeStagingFD() {
            if !fdClosed {
                fdClosed = true
                _ = close(fd)
            }
        }
        defer { closeStagingFD() }

        let chunks = planChunks(
            totalBytes: probe.totalBytes,
            maxWorkers: maxWorkers,
            minChunkBytes: minChunkBytes,
            supportsRanges: probe.supportsRanges
        )

        if probe.totalBytes > 0 {
            guard ftruncate(fd, off_t(probe.totalBytes)) == 0 else {
                throw ReleaseUpdateError.fileIO("ftruncate errno=\(errno)")
            }
        }

        let useMultiRange = chunks.count > 1
        do {
            if useMultiRange {
                try await downloadChunksConcurrently(
                    resolvedURL: probe.resolvedURL,
                    originalURL: asset.downloadURL,
                    etag: probe.etag,
                    chunks: chunks,
                    totalBytes: probe.totalBytes,
                    fd: fd,
                    allowLoopback: allowLoopback,
                    onProgress: onProgress
                )
            } else {
                try await downloadSingleStream(
                    url: probe.resolvedURL,
                    totalBytes: probe.totalBytes,
                    fd: fd,
                    allowLoopback: allowLoopback,
                    onProgress: onProgress
                )
            }
        } catch InternalChunkError.rangeNotSupported {
            // Server ignored Range header (returned 200); cleanly reset file and run single-stream.
            guard ftruncate(fd, 0) == 0 else {
                throw ReleaseUpdateError.fileIO("ftruncate reset errno=\(errno)")
            }
            try await downloadSingleStream(
                url: probe.resolvedURL,
                totalBytes: probe.totalBytes,
                fd: fd,
                allowLoopback: allowLoopback,
                onProgress: onProgress
            )
        }

        try Task.checkCancellation()
        _ = fsync(fd)
        closeStagingFD()

        // Verify size & SHA-256
        onVerifying()

        let attrs = try FileManager.default.attributesOfItem(atPath: stagingZip.path)
        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if probe.totalBytes > 0 && actualSize != probe.totalBytes {
            throw ReleaseUpdateError.incompleteDownload(expected: probe.totalBytes, actual: actualSize)
        }
        if actualSize <= 0 {
            throw ReleaseUpdateError.incompleteDownload(expected: max(1, probe.totalBytes), actual: 0)
        }

        var verified = false
        if let expectedHash = asset.expectedSHA256 {
            let actualHash = try computeFileSHA256(at: stagingZip)
            guard actualHash.caseInsensitiveCompare(expectedHash) == .orderedSame else {
                throw ReleaseUpdateError.sha256Mismatch(expected: expectedHash, actual: actualHash)
            }
            verified = true
        }

        let targetDir = destinationDirectory ?? defaultDownloadsDirectory()
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let finalZip = targetDir.appendingPathComponent(safeFileName)
        if FileManager.default.fileExists(atPath: finalZip.path) {
            try? FileManager.default.removeItem(at: finalZip)
        }
        do {
            try FileManager.default.moveItem(at: stagingZip, to: finalZip)
        } catch {
            // Cross-device move fallback
            try FileManager.default.copyItem(at: stagingZip, to: finalZip)
        }
        return (finalZip, verified)
    }

    private static func defaultDownloadsDirectory() -> URL {
        if let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            return dir
        }
        return FileManager.default.temporaryDirectory
    }

    private static func sanitizeFileName(_ raw: String, fallback: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        guard !base.isEmpty, base != ".", base != "..", !base.contains("/") else {
            return fallback
        }
        return base
    }

    private static func probeDownloadEndpoint(
        url: URL,
        fallbackSize: Int64,
        allowLoopback: Bool
    ) async throws -> ProbeMetadata {
        let delegate = RedirectGuardDelegate(allowLoopback: allowLoopback)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.setValue("Skypro/\(AppVersion.current)", forHTTPHeaderField: "User-Agent")

        do {
            let (_, resp) = try await session.data(for: req)
            if let blocked = delegate.blockedHost {
                throw ReleaseUpdateError.disallowedRedirect(blocked)
            }
            guard let http = resp as? HTTPURLResponse else {
                return ProbeMetadata(resolvedURL: url, totalBytes: fallbackSize, supportsRanges: false, etag: nil)
            }
            guard (200...299).contains(http.statusCode) else {
                // Some CDNs disallow HEAD (405/403) — fall back to single-stream GET cleanly.
                if http.statusCode == 405 || http.statusCode == 403 {
                    return ProbeMetadata(resolvedURL: url, totalBytes: fallbackSize, supportsRanges: false, etag: nil)
                }
                throw ReleaseUpdateError.httpError(http.statusCode)
            }
            let finalURL = http.url ?? url
            guard isAllowedRedirectURL(finalURL, allowLoopback: allowLoopback) else {
                throw ReleaseUpdateError.disallowedRedirect(finalURL.host ?? "unknown")
            }
            let clStr = http.value(forHTTPHeaderField: "Content-Length")
            let headerLen = clStr.flatMap { Int64($0) } ?? -1
            let total = headerLen > 0 ? headerLen : fallbackSize
            let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
            let supportsRanges = acceptRanges.contains("bytes") && total > 0
            let etag = http.value(forHTTPHeaderField: "ETag")
            return ProbeMetadata(resolvedURL: finalURL, totalBytes: total, supportsRanges: supportsRanges, etag: etag)
        } catch let err as ReleaseUpdateError {
            throw err
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let blocked = delegate.blockedHost {
                throw ReleaseUpdateError.disallowedRedirect(blocked)
            }
            throw error
        }
    }

    private static func downloadChunksConcurrently(
        resolvedURL: URL,
        originalURL: URL,
        etag: String?,
        chunks: [DownloadChunk],
        totalBytes: Int64,
        fd: Int32,
        allowLoopback: Bool,
        onProgress: @escaping @Sendable (UpdateDownloadProgress) -> Void
    ) async throws {
        let tracker = ProgressTracker(
            chunkCount: chunks.count,
            totalBytes: totalBytes,
            onProgress: onProgress
        )
        let urlBox = RefreshableURLBox(initialURL: resolvedURL)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for chunk in chunks {
                group.addTask {
                    var lastErr: Error?
                    let maxAttempts = 3
                    for attempt in 1...maxAttempts {
                        try Task.checkCancellation()
                        tracker.resetChunk(chunk.index)
                        let currentURL = urlBox.currentURL()
                        do {
                            try await runSingleChunkTransfer(
                                url: currentURL,
                                chunk: chunk,
                                etag: etag,
                                fd: fd,
                                allowLoopback: allowLoopback,
                                tracker: tracker
                            )
                            return
                        } catch InternalChunkError.rangeNotSupported {
                            throw InternalChunkError.rangeNotSupported
                        } catch InternalChunkError.fatal(let err) {
                            throw err
                        } catch InternalChunkError.retryable(let err) {
                            lastErr = err
                            if attempt < maxAttempts {
                                // If signed CDN URL expired (403/410), refresh redirect once from original URL
                                if case ReleaseUpdateError.httpError(let code) = err, (code == 403 || code == 410) {
                                    if let reprobed = try? await probeDownloadEndpoint(
                                        url: originalURL,
                                        fallbackSize: totalBytes,
                                        allowLoopback: allowLoopback
                                    ) {
                                        urlBox.update(reprobed.resolvedURL)
                                    }
                                }
                                let backoffNs = UInt64(attempt) * 450_000_000
                                try await Task.sleep(nanoseconds: backoffNs)
                            }
                        }
                    }
                    throw lastErr ?? ReleaseUpdateError.httpError(0)
                }
            }

            do {
                for try await _ in group {}
            } catch {
                group.cancelAll()
                throw error
            }
        }
        tracker.emitFinal()
    }

    private static func downloadSingleStream(
        url: URL,
        totalBytes: Int64,
        fd: Int32,
        allowLoopback: Bool,
        onProgress: @escaping @Sendable (UpdateDownloadProgress) -> Void
    ) async throws {
        let tracker = ProgressTracker(chunkCount: 1, totalBytes: totalBytes, onProgress: onProgress)
        let chunk = DownloadChunk(index: 0, start: 0, end: -1)
        var lastErr: Error?
        for attempt in 1...2 {
            try Task.checkCancellation()
            tracker.resetChunk(0)
            if attempt > 1 {
                _ = ftruncate(fd, 0)
            }
            do {
                try await runSingleChunkTransfer(
                    url: url,
                    chunk: chunk,
                    etag: nil,
                    fd: fd,
                    allowLoopback: allowLoopback,
                    tracker: tracker
                )
                tracker.emitFinal()
                return
            } catch InternalChunkError.fatal(let err) {
                throw err
            } catch InternalChunkError.retryable(let err) {
                lastErr = err
                if attempt < 2 {
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        }
        throw lastErr ?? ReleaseUpdateError.httpError(0)
    }

    private static func runSingleChunkTransfer(
        url: URL,
        chunk: DownloadChunk,
        etag: String?,
        fd: Int32,
        allowLoopback: Bool,
        tracker: ProgressTracker
    ) async throws {
        let driver = ChunkTransferDriver(
            chunk: chunk,
            fd: fd,
            allowLoopback: allowLoopback,
            tracker: tracker
        )
        // Dedicated ephemeral session per worker guarantees independent TCP sockets even over HTTP/2.
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 180
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg, delegate: driver, delegateQueue: nil)

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Skypro/\(AppVersion.current)", forHTTPHeaderField: "User-Agent")
        if chunk.end >= chunk.start {
            req.setValue("bytes=\(chunk.start)-\(chunk.end)", forHTTPHeaderField: "Range")
            if let etag = etag, !etag.isEmpty {
                req.setValue(etag, forHTTPHeaderField: "If-Range")
            }
        }

        let task = session.dataTask(with: req)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    driver.start(task: task, session: session, continuation: cont)
                }
            } onCancel: {
                driver.cancel()
            }
        } catch is ReleaseRangeNotSupportedSignal {
            throw InternalChunkError.rangeNotSupported
        } catch let sig as RetryableTransferSignal {
            throw InternalChunkError.retryable(sig.underlying)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw InternalChunkError.fatal(error)
        }
    }

    // MARK: In-App Extract, Verify, Swap & Relaunch

    static func installDownloadedZipAndRelaunch(zipURL: URL) throws -> InstallActionOutcome {
        let fm = FileManager.default
        let extractDir = fm.temporaryDirectory
            .appendingPathComponent("SkyproInstall-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        // 1) Extract verified zip with ditto (preserves macOS bundle symlinks & permissions)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-xk", zipURL.path, extractDir.path]
        let errPipe = Pipe()
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = errPipe
        try ditto.run()
        ditto.waitUntilExit()
        if ditto.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errMsg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            try? fm.removeItem(at: extractDir)
            throw ReleaseUpdateError.extractFailed(errMsg.isEmpty ? "ditto rc=\(ditto.terminationStatus)" : errMsg)
        }

        // 2) Locate and validate Skypro.app inside extracted directory
        let stagedApp = extractDir.appendingPathComponent("Skypro.app", isDirectory: true)
        let plistURL = stagedApp.appendingPathComponent("Contents/Info.plist")
        let execURL = stagedApp.appendingPathComponent("Contents/MacOS/Skypro")
        guard fm.fileExists(atPath: stagedApp.path),
              fm.isExecutableFile(atPath: execURL.path),
              let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              (plist["CFBundleIdentifier"] as? String) == "com.skypro.app" else {
            try? fm.removeItem(at: extractDir)
            throw ReleaseUpdateError.invalidAppBundle("missing com.skypro.app binary")
        }

        // 3) Check target install bundle is writable (e.g. /Applications/Skypro.app)
        let targetApp = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let parentDir = targetApp.deletingLastPathComponent()
        guard targetApp.pathExtension == "app",
              fm.isWritableFile(atPath: parentDir.path) else {
            try? fm.removeItem(at: extractDir)
            return .revealInFinder(zipURL: zipURL)
        }

        // Best-effort clear quarantine attribute on freshly verified extracted bundle
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-dr", "com.apple.quarantine", stagedApp.path]
        xattr.standardOutput = FileHandle.nullDevice
        xattr.standardError = FileHandle.nullDevice
        try? xattr.run()
        xattr.waitUntilExit()

        // 4) Launch detached swap-and-relaunch helper using strictly positional arguments (zero shell interpolation)
        let script = """
        OLD_PID="$1"
        STAGED="$2"
        TARGET="$3"
        WORK="$4"
        BACKUP="${TARGET}.skypro-old.$$"
        i=0
        while [ "$i" -lt 80 ] && kill -0 "$OLD_PID" 2>/dev/null; do
          sleep 0.1
          i=$((i + 1))
        done
        if [ -e "$TARGET" ]; then
          mv "$TARGET" "$BACKUP" || { rm -rf "$WORK"; exit 1; }
        fi
        if mv "$STAGED" "$TARGET" 2>/dev/null || ditto "$STAGED" "$TARGET"; then
          rm -rf "$BACKUP" "$WORK"
          open -n "$TARGET"
        else
          rm -rf "$TARGET"
          [ -e "$BACKUP" ] && mv "$BACKUP" "$TARGET"
          rm -rf "$WORK"
          exit 1
        fi
        """

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", script, "_", "\(getpid())", stagedApp.path, targetApp.path, extractDir.path]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()

        return .relaunching
    }
}

// MARK: - Internal Thread-Safe Transfer Helpers

private final class RefreshableURLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var url: URL

    init(initialURL: URL) {
        self.url = initialURL
    }

    func currentURL() -> URL {
        lock.lock()
        defer { lock.unlock() }
        return url
    }

    func update(_ next: URL) {
        lock.lock()
        url = next
        lock.unlock()
    }
}

private final class RedirectGuardDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let allowLoopback: Bool
    private let lock = NSLock()
    private var _blockedHost: String?

    var blockedHost: String? {
        lock.lock()
        defer { lock.unlock() }
        return _blockedHost
    }

    init(allowLoopback: Bool) {
        self.allowLoopback = allowLoopback
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let target = request.url, ReleaseUpdater.isAllowedRedirectURL(target, allowLoopback: allowLoopback) {
            completionHandler(request)
        } else {
            lock.lock()
            _blockedHost = request.url?.host ?? "unknown"
            lock.unlock()
            completionHandler(nil)
        }
    }
}

private final class ProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var chunkBytes: [Int64]
    private var totalBytes: Int64
    private var lastReportTime: TimeInterval
    private var windowStartTime: TimeInterval
    private var windowStartBytes: Int64
    private var smoothedSpeed: Double = 0
    private var activeCount: Int
    private let onProgress: @Sendable (UpdateDownloadProgress) -> Void

    init(chunkCount: Int, totalBytes: Int64, onProgress: @escaping @Sendable (UpdateDownloadProgress) -> Void) {
        self.chunkBytes = Array(repeating: 0, count: max(1, chunkCount))
        self.totalBytes = totalBytes
        let now = ProcessInfo.processInfo.systemUptime
        self.lastReportTime = 0
        self.windowStartTime = now
        self.windowStartBytes = 0
        self.activeCount = max(1, chunkCount)
        self.onProgress = onProgress
    }

    func updateTotalIfUnknown(_ total: Int64) {
        guard total > 0 else { return }
        lock.lock()
        if totalBytes <= 0 {
            totalBytes = total
        }
        lock.unlock()
    }

    func resetChunk(_ index: Int) {
        lock.lock()
        if index >= 0 && index < chunkBytes.count {
            chunkBytes[index] = 0
        }
        lock.unlock()
    }

    func addBytes(_ delta: Int64, chunkIndex: Int) {
        var snapshot: UpdateDownloadProgress?
        lock.lock()
        if chunkIndex >= 0 && chunkIndex < chunkBytes.count {
            chunkBytes[chunkIndex] += delta
        }
        let now = ProcessInfo.processInfo.systemUptime
        if (now - lastReportTime) >= 0.08 {
            let received = chunkBytes.reduce(0, +)
            let dt = now - windowStartTime
            if dt >= 0.25 {
                let inst = Double(max(0, received - windowStartBytes)) / dt
                smoothedSpeed = smoothedSpeed == 0 ? inst : (smoothedSpeed * 0.65 + inst * 0.35)
                windowStartTime = now
                windowStartBytes = received
            }
            lastReportTime = now
            snapshot = UpdateDownloadProgress(
                bytesReceived: received,
                totalBytes: totalBytes,
                bytesPerSecond: smoothedSpeed,
                activeThreads: activeCount
            )
        }
        lock.unlock()
        if let snap = snapshot {
            onProgress(snap)
        }
    }

    func emitFinal() {
        lock.lock()
        let received = chunkBytes.reduce(0, +)
        let finalTotal = totalBytes > 0 ? totalBytes : received
        let snap = UpdateDownloadProgress(
            bytesReceived: received,
            totalBytes: finalTotal,
            bytesPerSecond: smoothedSpeed,
            activeThreads: activeCount
        )
        lock.unlock()
        onProgress(snap)
    }
}

private final class ChunkTransferDriver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let chunk: DownloadChunk
    private let fd: Int32
    private let allowLoopback: Bool
    private let tracker: ProgressTracker

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var receivedInChunk: Int64 = 0
    private var customFailure: Error?
    private var cancelled = false
    private var finished = false

    init(chunk: DownloadChunk, fd: Int32, allowLoopback: Bool, tracker: ProgressTracker) {
        self.chunk = chunk
        self.fd = fd
        self.allowLoopback = allowLoopback
        self.tracker = tracker
    }

    func start(task: URLSessionDataTask, session: URLSession, continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if cancelled {
            finished = true
            lock.unlock()
            session.invalidateAndCancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.task = task
        self.session = session
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        lock.unlock()
        t?.cancel()
    }

    private func complete(with result: Result<Void, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let sess = session
        session = nil
        task = nil
        lock.unlock()

        sess?.invalidateAndCancel()
        switch result {
        case .success:
            cont?.resume(returning: ())
        case .failure(let err):
            cont?.resume(throwing: err)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let target = request.url, ReleaseUpdater.isAllowedRedirectURL(target, allowLoopback: allowLoopback) {
            completionHandler(request)
        } else {
            lock.lock()
            customFailure = ReleaseUpdateError.disallowedRedirect(request.url?.host ?? "unknown")
            lock.unlock()
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            lock.lock()
            customFailure = ReleaseUpdateError.httpError(0)
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        if chunk.end >= chunk.start {
            if http.statusCode == 200 {
                // Server ignored Range header
                lock.lock()
                customFailure = RangeFallbackMarker()
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            guard http.statusCode == 206 else {
                lock.lock()
                customFailure = ReleaseUpdateError.httpError(http.statusCode)
                lock.unlock()
                completionHandler(.cancel)
                return
            }
        } else {
            guard http.statusCode == 200 || http.statusCode == 206 else {
                lock.lock()
                customFailure = ReleaseUpdateError.httpError(http.statusCode)
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > 0 {
                if http.expectedContentLength > ReleaseUpdater.maxAllowedDownloadBytes {
                    lock.lock()
                    customFailure = ReleaseUpdateError.sizeExceeded
                    lock.unlock()
                    completionHandler(.cancel)
                    return
                }
                tracker.updateTotalIfUnknown(http.expectedContentLength)
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let count = Int64(data.count)

        lock.lock()
        let writeOffset = chunk.start + receivedInChunk
        if chunk.end >= chunk.start {
            if receivedInChunk + count > chunk.length {
                customFailure = ReleaseUpdateError.incompleteDownload(
                    expected: chunk.length,
                    actual: receivedInChunk + count
                )
                lock.unlock()
                dataTask.cancel()
                return
            }
        } else {
            if receivedInChunk + count > ReleaseUpdater.maxAllowedDownloadBytes {
                customFailure = ReleaseUpdateError.sizeExceeded
                lock.unlock()
                dataTask.cancel()
                return
            }
        }
        receivedInChunk += count
        lock.unlock()

        let writeErr = pwriteAll(fd: fd, data: data, offset: writeOffset)
        if let err = writeErr {
            lock.lock()
            customFailure = err
            lock.unlock()
            dataTask.cancel()
            return
        }
        tracker.addBytes(count, chunkIndex: chunk.index)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let recorded = customFailure
        let gotBytes = receivedInChunk
        lock.unlock()

        if recorded is RangeFallbackMarker {
            complete(with: .failure(ReleaseRangeNotSupportedSignal()))
            return
        }
        if let err = recorded {
            if case ReleaseUpdateError.httpError(let code) = err, (code >= 500 || code == 429 || code == 403 || code == 410) {
                complete(with: .failure(RetryableTransferSignal(underlying: err)))
            } else {
                complete(with: .failure(err))
            }
            return
        }
        if let error = error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                complete(with: .failure(CancellationError()))
            } else {
                complete(with: .failure(RetryableTransferSignal(underlying: error)))
            }
            return
        }
        if chunk.end >= chunk.start && gotBytes != chunk.length {
            complete(with: .failure(RetryableTransferSignal(
                underlying: ReleaseUpdateError.incompleteDownload(expected: chunk.length, actual: gotBytes)
            )))
            return
        }
        complete(with: .success(()))
    }

    private func pwriteAll(fd: Int32, data: Data, offset: Int64) -> Error? {
        return data.withUnsafeBytes { rawBuf -> Error? in
            guard let base = rawBuf.baseAddress else { return nil }
            var written = 0
            while written < rawBuf.count {
                let rc = pwrite(fd, base.advanced(by: written), rawBuf.count - written, off_t(offset + Int64(written)))
                if rc < 0 {
                    if errno == EINTR { continue }
                    return ReleaseUpdateError.fileIO("pwrite errno=\(errno)")
                }
                if rc == 0 {
                    return ReleaseUpdateError.fileIO("pwrite returned 0")
                }
                written += rc
            }
            return nil
        }
    }
}

private struct RangeFallbackMarker: Error {}
private struct ReleaseRangeNotSupportedSignal: Error {}
private struct RetryableTransferSignal: Error {
    let underlying: Error
}
