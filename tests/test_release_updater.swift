import CryptoKit
import Darwin
import Foundation

// MARK: - Minimal In-Process Loopback HTTP/1.1 Server (Supports HEAD, Range 206, 200 Fallback, 302 Redirect)

private final class LoopbackHTTPServer: @unchecked Sendable {
    private let listenFD: Int32
    let port: UInt16
    private let payload: Data
    private let supportsRanges: Bool
    private let etag: String
    private let lock = NSLock()
    private var stopFlag = false
    private var _rangeRequestsSeen = 0
    private var _totalGetRequests = 0

    var rangeRequestsSeen: Int {
        lock.lock()
        defer { lock.unlock() }
        return _rangeRequestsSeen
    }

    var totalGetRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return _totalGetRequests
    }

    init(payload: Data, supportsRanges: Bool, etag: String = "\"skypro-test-etag\"") {
        self.payload = payload
        self.supportsRanges = supportsRanges
        self.etag = etag

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        precondition(fd >= 0, "socket() failed")
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(bindRC == 0, "bind() failed")
        precondition(listen(fd, 32) == 0, "listen() failed")

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.lock()
        stopFlag = true
        lock.unlock()
        _ = Darwin.close(listenFD)
    }

    private func acceptLoop() {
        while true {
            let cfd = accept(listenFD, nil, nil)
            if cfd < 0 {
                lock.lock()
                let done = stopFlag
                lock.unlock()
                if done { break }
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(cfd)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { _ = Darwin.close(fd) }
        var buf = [UInt8](repeating: 0, count: 4096)
        var reqData = Data()
        while reqData.count < 16384 {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            reqData.append(buf, count: n)
            if reqData.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }
        guard let reqStr = String(data: reqData, encoding: .utf8) else { return }
        let lines = reqStr.components(separatedBy: "\r\n")
        guard let first = lines.first else { return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let path = String(parts[1])

        // Simulate GitHub 302 redirect from /download -> /cdn
        if path == "/download" {
            let resp = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/cdn\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAll(fd, Data(resp.utf8))
            return
        }

        if path == "/bad-redirect" {
            let resp = "HTTP/1.1 302 Found\r\nLocation: https://evil.example.com/payload.zip\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAll(fd, Data(resp.utf8))
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = line.dropFirst("range:".count).trimmingCharacters(in: .whitespaces)
            }
        }

        if method == "HEAD" {
            var hdr = "HTTP/1.1 200 OK\r\n"
            hdr += "Content-Length: \(payload.count)\r\n"
            if supportsRanges {
                hdr += "Accept-Ranges: bytes\r\n"
            }
            hdr += "ETag: \(etag)\r\n"
            hdr += "Connection: close\r\n\r\n"
            sendAll(fd, Data(hdr.utf8))
            return
        }

        if method == "GET" {
            lock.lock()
            _totalGetRequests += 1
            lock.unlock()

            if supportsRanges, let rh = rangeHeader, rh.hasPrefix("bytes=") {
                let spec = String(rh.dropFirst("bytes=".count))
                let bounds = spec.split(separator: "-")
                if bounds.count == 2,
                   let start = Int(bounds[0]),
                   let end = Int(bounds[1]),
                   start >= 0, end >= start, end < payload.count {
                    lock.lock()
                    _rangeRequestsSeen += 1
                    lock.unlock()
                    let slice = payload.subdata(in: start..<(end + 1))
                    var hdr = "HTTP/1.1 206 Partial Content\r\n"
                    hdr += "Content-Length: \(slice.count)\r\n"
                    hdr += "Content-Range: bytes \(start)-\(end)/\(payload.count)\r\n"
                    hdr += "Accept-Ranges: bytes\r\n"
                    hdr += "ETag: \(etag)\r\n"
                    hdr += "Connection: close\r\n\r\n"
                    sendAll(fd, Data(hdr.utf8))
                    sendAll(fd, slice)
                    return
                }
            }

            var hdr = "HTTP/1.1 200 OK\r\n"
            hdr += "Content-Length: \(payload.count)\r\n"
            hdr += "Connection: close\r\n\r\n"
            sendAll(fd, Data(hdr.utf8))
            sendAll(fd, payload)
        }
    }

    private func sendAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

// MARK: - Assertions

private func check(_ cond: Bool, _ msg: String, file: StaticString = #file, line: UInt = #line) {
    if !cond {
        fputs("FAIL [\(file):\(line)]: \(msg)\n", stderr)
        exit(1)
    }
}

private func runURLAndDigestTests() {
    // Allowlisted URLs
    check(ReleaseUpdater.isAllowedAssetDownloadURL(
        URL(string: "https://github.com/tu95/Skypro/releases/download/v0.0.5/Skypro-v0.0.5-macOS-arm64.zip")!
    ), "valid github download url must pass")
    check(!ReleaseUpdater.isAllowedAssetDownloadURL(
        URL(string: "http://github.com/tu95/Skypro/releases/download/v0.0.5/Skypro-v0.0.5-macOS-arm64.zip")!
    ), "non-https download url must fail")
    check(!ReleaseUpdater.isAllowedAssetDownloadURL(
        URL(string: "https://github.com/other/Skypro/releases/download/v0.0.5/Skypro.zip")!
    ), "foreign repo url must fail")
    check(!ReleaseUpdater.isAllowedAssetDownloadURL(
        URL(string: "https://github.com/tu95/Skypro/releases/download/v0.0.5/../../evil.zip")!
    ), "path traversal download url must fail")

    // Redirect allowlist
    check(ReleaseUpdater.isAllowedRedirectURL(
        URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/1/2?sig=abc")!
    ), "release-assets.githubusercontent.com must pass")
    check(ReleaseUpdater.isAllowedRedirectURL(
        URL(string: "https://objects.githubusercontent.com/abc")!
    ), "objects.githubusercontent.com must pass")
    check(!ReleaseUpdater.isAllowedRedirectURL(
        URL(string: "https://evil-githubusercontent.com/abc")!
    ), "spoofed suffix domain must fail")
    check(!ReleaseUpdater.isAllowedRedirectURL(
        URL(string: "http://objects.githubusercontent.com/abc")!
    ), "http redirect must fail")

    // SHA-256 digest parsing
    let validHex = String(repeating: "a1b2c3d4", count: 8)
    check(ReleaseUpdater.parseSHA256Digest("sha256:\(validHex.uppercased())") == validHex, "valid sha256 digest")
    check(ReleaseUpdater.parseSHA256Digest("md5:\(validHex)") == nil, "non-sha256 rejected")
    check(ReleaseUpdater.parseSHA256Digest("sha256:abcd") == nil, "short sha256 rejected")
    check(ReleaseUpdater.parseSHA256Digest("sha256:\(String(repeating: "z", count: 64))") == nil, "non-hex rejected")

    // JSON parsing
    let json = """
    {
      "tag_name": "v0.0.6",
      "html_url": "https://github.com/tu95/Skypro/releases/tag/v0.0.6",
      "assets": [
        {
          "name": "checksums.txt",
          "size": 120,
          "browser_download_url": "https://github.com/tu95/Skypro/releases/download/v0.0.6/checksums.txt"
        },
        {
          "name": "Skypro-v0.0.6-macOS-arm64.zip",
          "size": 4143143,
          "digest": "sha256:\(validHex)",
          "browser_download_url": "https://github.com/tu95/Skypro/releases/download/v0.0.6/Skypro-v0.0.6-macOS-arm64.zip"
        }
      ]
    }
    """
    let parsed = try! ReleaseUpdater.parseReleaseJSON(Data(json.utf8), currentVersion: "0.0.5")
    check(parsed != nil, "newer release parsed")
    check(parsed?.version == "0.0.6", "normalized version")
    check(parsed?.fileName == "Skypro-v0.0.6-macOS-arm64.zip", "arm64 zip selected")
    check(parsed?.expectedSize == 4143143, "size parsed")
    check(parsed?.expectedSHA256 == validHex, "sha256 parsed")
    check(try! ReleaseUpdater.parseReleaseJSON(Data(json.utf8), currentVersion: "0.0.6") == nil, "same version returns nil")

    print("[PASS] ReleaseUpdater URL allowlist, redirect guard, SHA-256 & JSON parsing")
}

private func runChunkPlannerTests() {
    // 4.14 MB with 6 workers
    let chunks = ReleaseUpdater.planChunks(totalBytes: 4_143_143, maxWorkers: 6, minChunkBytes: 256 * 1024, supportsRanges: true)
    check(chunks.count == 6, "expected 6 chunks, got \(chunks.count)")
    var expectedStart: Int64 = 0
    for (idx, c) in chunks.enumerated() {
        check(c.index == idx, "chunk index matches")
        check(c.start == expectedStart, "contiguous start")
        check(c.end >= c.start, "non-empty chunk")
        expectedStart = c.end + 1
    }
    check(expectedStart == 4_143_143, "exact total coverage")

    // Small file below 2 * minChunkBytes -> 1 chunk
    let small = ReleaseUpdater.planChunks(totalBytes: 300_000, maxWorkers: 6, minChunkBytes: 256 * 1024, supportsRanges: true)
    check(small.count == 1 && small[0].start == 0 && small[0].end == 299_999, "small file single chunk")

    // Range unsupported -> 1 chunk
    let noRange = ReleaseUpdater.planChunks(totalBytes: 4_143_143, maxWorkers: 6, minChunkBytes: 256 * 1024, supportsRanges: false)
    check(noRange.count == 1, "no range single chunk")

    print("[PASS] ReleaseUpdater chunk range planner (exact coverage & edge cases)")
}

private func makeDeterministicPayload(size: Int) -> (Data, String) {
    var bytes = [UInt8](repeating: 0, count: size)
    var x: UInt64 = 0x9E3779B97F4A7C15
    for i in 0..<size {
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        bytes[i] = UInt8(truncatingIfNeeded: x &* 0x2545F4914F6CDD1D >> 56)
    }
    let data = Data(bytes)
    let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return (data, sha)
}

private func runLoopbackDownloadTests() async {
    let (payload, sha256) = makeDeterministicPayload(size: 1_536_789) // ~1.5 MiB
    let tmpDest = FileManager.default.temporaryDirectory
        .appendingPathComponent("SkyproUpdaterTest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDest) }

    // Test 1: 6-thread parallel Range download across 302 redirect + SHA-256 verification
    do {
        let server = LoopbackHTTPServer(payload: payload, supportsRanges: true)
        defer { server.stop() }

        let asset = ReleaseAsset(
            version: "0.0.6",
            tagName: "v0.0.6",
            fileName: "Skypro-v0.0.6-macOS-arm64.zip",
            downloadURL: URL(string: "http://127.0.0.1:\(server.port)/download")!,
            releasePageURL: URL(string: "https://github.com/tu95/Skypro/releases/tag/v0.0.6")!,
            expectedSize: Int64(payload.count),
            expectedSHA256: sha256
        )

        final class TestProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _sawVerify = false
            private var _maxBytes: Int64 = 0

            func recordBytes(_ n: Int64) {
                lock.lock()
                if n > _maxBytes { _maxBytes = n }
                lock.unlock()
            }
            func markVerify() {
                lock.lock()
                _sawVerify = true
                lock.unlock()
            }
            var sawVerify: Bool {
                lock.lock(); defer { lock.unlock() }
                return _sawVerify
            }
            var maxBytes: Int64 {
                lock.lock(); defer { lock.unlock() }
                return _maxBytes
            }
        }
        let box = TestProgressBox()

        let (zipURL, verified) = try! await ReleaseUpdater.downloadAsset(
            asset,
            destinationDirectory: tmpDest,
            maxWorkers: 6,
            minChunkBytes: 128 * 1024,
            allowLoopback: true,
            onProgress: { p in box.recordBytes(p.bytesReceived) },
            onVerifying: { box.markVerify() }
        )

        check(verified, "sha256 verified flag must be true")
        check(box.sawVerify, "verifying callback invoked")
        check(box.maxBytes == Int64(payload.count), "progress reached 100%")
        check(server.rangeRequestsSeen == 6, "expected 6 concurrent Range requests, got \(server.rangeRequestsSeen)")
        let downloaded = try! Data(contentsOf: zipURL)
        check(downloaded == payload, "reassembled file matches byte-for-byte")
        print("[PASS] Multi-threaded 6-worker loopback Range download + 302 redirect + SHA-256")
    }

    // Test 2: SHA-256 mismatch must fail and leave no corrupt zip at destination
    do {
        let server = LoopbackHTTPServer(payload: payload, supportsRanges: true)
        defer { server.stop() }
        let badDest = tmpDest.appendingPathComponent("badhash", isDirectory: true)
        let badAsset = ReleaseAsset(
            version: "0.0.6",
            tagName: "v0.0.6",
            fileName: "Skypro-bad.zip",
            downloadURL: URL(string: "http://127.0.0.1:\(server.port)/cdn")!,
            releasePageURL: URL(string: "https://github.com/tu95/Skypro/releases/tag/v0.0.6")!,
            expectedSize: Int64(payload.count),
            expectedSHA256: String(repeating: "0", count: 64)
        )
        var failedWithMismatch = false
        do {
            _ = try await ReleaseUpdater.downloadAsset(
                badAsset,
                destinationDirectory: badDest,
                maxWorkers: 4,
                minChunkBytes: 128 * 1024,
                allowLoopback: true,
                onProgress: { _ in },
                onVerifying: {}
            )
        } catch ReleaseUpdateError.sha256Mismatch {
            failedWithMismatch = true
        } catch {
            check(false, "unexpected error on bad sha256: \(error)")
        }
        check(failedWithMismatch, "mismatched SHA-256 must throw sha256Mismatch")
        check(!FileManager.default.fileExists(atPath: badDest.appendingPathComponent("Skypro-bad.zip").path),
              "corrupt zip must never be moved to destination")
        print("[PASS] SHA-256 mismatch rejection & zero corrupt output")
    }

    // Test 3: Fallback to single-stream when server does not advertise Accept-Ranges
    do {
        let server = LoopbackHTTPServer(payload: payload, supportsRanges: false)
        defer { server.stop() }
        let fbDest = tmpDest.appendingPathComponent("fallback", isDirectory: true)
        let asset = ReleaseAsset(
            version: "0.0.6",
            tagName: "v0.0.6",
            fileName: "Skypro-single.zip",
            downloadURL: URL(string: "http://127.0.0.1:\(server.port)/cdn")!,
            releasePageURL: URL(string: "https://github.com/tu95/Skypro/releases/tag/v0.0.6")!,
            expectedSize: Int64(payload.count),
            expectedSHA256: sha256
        )
        let (zipURL, verified) = try! await ReleaseUpdater.downloadAsset(
            asset,
            destinationDirectory: fbDest,
            maxWorkers: 6,
            minChunkBytes: 128 * 1024,
            allowLoopback: true,
            onProgress: { _ in },
            onVerifying: {}
        )
        check(verified, "single-stream sha256 verified")
        check(server.rangeRequestsSeen == 0 && server.totalGetRequests == 1, "single stream used 1 GET")
        check((try! Data(contentsOf: zipURL)) == payload, "single-stream bytes match")
        print("[PASS] Single-stream fallback when server omits Accept-Ranges")
    }

    // Test 4: Untrusted redirect blocked
    do {
        let server = LoopbackHTTPServer(payload: payload, supportsRanges: true)
        defer { server.stop() }
        let asset = ReleaseAsset(
            version: "0.0.6",
            tagName: "v0.0.6",
            fileName: "Skypro-evil.zip",
            downloadURL: URL(string: "http://127.0.0.1:\(server.port)/bad-redirect")!,
            releasePageURL: URL(string: "https://github.com/tu95/Skypro/releases/tag/v0.0.6")!,
            expectedSize: Int64(payload.count),
            expectedSHA256: sha256
        )
        var blocked = false
        do {
            _ = try await ReleaseUpdater.downloadAsset(
                asset,
                destinationDirectory: tmpDest,
                allowLoopback: true,
                onProgress: { _ in },
                onVerifying: {}
            )
        } catch ReleaseUpdateError.disallowedRedirect(let host) {
            blocked = (host == "evil.example.com")
        } catch {
            check(false, "unexpected error on bad redirect: \(error)")
        }
        check(blocked, "untrusted redirect host must be blocked")
        print("[PASS] Untrusted redirect host blocked cleanly")
    }
}

@main
struct TestReleaseUpdaterMain {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        runURLAndDigestTests()
        runChunkPlannerTests()
        await runLoopbackDownloadTests()
        print("ALL RELEASE UPDATER TESTS PASSED!")
    }
}
