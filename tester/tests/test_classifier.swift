import Darwin
import Foundation

private var failures = 0

private func expect(_ cond: Bool, _ msg: String, file: String = #file, line: Int = #line) {
    if !cond {
        fputs("FAIL [\(file):\(line)] \(msg)\n", stderr)
        failures += 1
    }
}

private func filePermissions(_ path: String) -> Int {
    var st = stat()
    guard stat(path, &st) == 0 else { return -1 }
    return Int(st.st_mode & 0o777)
}

private func isDirectory(_ path: String) -> Bool {
    var st = stat()
    guard stat(path, &st) == 0 else { return false }
    return (st.st_mode & S_IFMT) == S_IFDIR
}

private func runClassifierTests() {
    let fakeResolver: (Int64) -> String = { pid in
        pid < 0 ? "异常PID(\(pid))" : "FakeProc"
    }

    let hw = EventClassifier.classify(f41: 0, f87: 0x10003c65e, f42: 0, isPrimaryEventType: true, processNameResolver: fakeResolver)
    expect(hw.verdict == .hardwarePass, "Expected hardwarePass, got \(hw.verdict)")
    expect(hw.sourceVerdict == "放行(硬件事件)", "Unexpected sourceVerdict: \(hw.sourceVerdict)")

    let synPos = EventClassifier.classify(f41: 12345, f87: 0x10003c65e, f42: 0, isPrimaryEventType: true, processNameResolver: fakeResolver)
    expect(synPos.verdict == .syntheticPid, "Expected syntheticPid for positive f41")
    expect(synPos.sourceLabel.contains("FakeProc(pid=12345)"), "Unexpected sourceLabel: \(synPos.sourceLabel)")

    let synNeg = EventClassifier.classify(f41: -1, f87: 0x10003c65e, f42: 0, isPrimaryEventType: true, processNameResolver: fakeResolver)
    expect(synNeg.verdict == .syntheticPid, "Expected syntheticPid for negative f41")
    expect(synNeg.sourceLabel.contains("pid=-1"), "Unexpected negative PID sourceLabel: \(synNeg.sourceLabel)")

    let noDevPrimary = EventClassifier.classify(f41: 0, f87: 0, f42: 0, isPrimaryEventType: true, processNameResolver: fakeResolver)
    expect(noDevPrimary.verdict == .suspiciousNoDevice, "Expected suspiciousNoDevice on primary event with f87=0")
    expect(noDevPrimary.sourceVerdict.contains("无硬件设备ID"), "Expected 无硬件设备ID marker")

    let noDevNeutral = EventClassifier.classify(f41: 0, f87: 0, f42: 0, isPrimaryEventType: false, processNameResolver: fakeResolver)
    expect(noDevNeutral.verdict == .neutralInfo, "Expected neutralInfo on non-primary event with f87=0")

    let ud = EventClassifier.classify(f41: 0, f87: 0x10003c65e, f42: 0x00534B5950524F00, isPrimaryEventType: true, processNameResolver: fakeResolver)
    expect(ud.verdict == .suspiciousUserData, "Expected suspiciousUserData when f42 != 0")

    expect(EventClassifier.formatUserData(0) == "0", "formatUserData(0) must be exact '0'")
    expect(EventClassifier.formatUserData(0x00534B5950524F00) == "0x534b5950524f00", "formatUserData(non-zero) should be hex")
    expect(EventClassifier.formatDeviceID(0x10003c65e) == "0x10003c65e", "formatDeviceID should be hex")
    expect(EventClassifier.formatDeviceID(0) == "0x0", "formatDeviceID(0) should be 0x0")

    expect(ProcessResolver.name(for: 0) == "硬件HID", "PID 0 should resolve to 硬件HID")
    expect(ProcessResolver.name(for: -42).contains("-42"), "Negative PID should report 异常PID")
    expect(ProcessResolver.stateIDDescription(1) == "1(HID)", "f45=1 should format as 1(HID)")
    expect(ProcessResolver.stateIDDescription(-1) == "-1(Private)", "f45=-1 should format as -1(Private)")

    print("  [PASS] EventClassifier & ProcessResolver assertions")
}

private func runLogWriterTests() {
    let savedHome = getenv("HOME").map { String(cString: $0) }
    let savedTargetLog = getenv("SKYPRO_E2E_TARGET_LOG").map { String(cString: $0) }
    let savedLegacyTargetLog = getenv("SKYDRIVER_E2E_TARGET_LOG").map { String(cString: $0) }
    defer {
        if let h = savedHome { setenv("HOME", h, 1) } else { unsetenv("HOME") }
        if let l = savedTargetLog { setenv("SKYPRO_E2E_TARGET_LOG", l, 1) } else { unsetenv("SKYPRO_E2E_TARGET_LOG") }
        if let l = savedLegacyTargetLog { setenv("SKYDRIVER_E2E_TARGET_LOG", l, 1) } else { unsetenv("SKYDRIVER_E2E_TARGET_LOG") }
    }
    // Start from a clean slate so an ambient legacy override never leaks into later assertions.
    unsetenv("SKYPRO_E2E_TARGET_LOG")
    unsetenv("SKYDRIVER_E2E_TARGET_LOG")

    let tempRoot = NSTemporaryDirectory() + "skypro_tester_unit_\(UUID().uuidString)"
    try? FileManager.default.createDirectory(atPath: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempRoot) }

    // 1) Default log path must be the private per-user location, never /tmp.
    let defaultPath = EventLogWriter.defaultPath
    expect(defaultPath.hasSuffix("/Library/Logs/SkyproTester/tester_events.log"),
           "Default log path should live under ~/Library/Logs/SkyproTester, got \(defaultPath)")
    expect(defaultPath != "/tmp/skypro_tester_events.log", "Default log path must not be the legacy /tmp path")
    expect(!defaultPath.hasPrefix("/tmp/") && !defaultPath.hasPrefix("/private/tmp/"),
           "Default log path must not be under /tmp, got \(defaultPath)")

    // 2) Explicit path: 0600 creation, POSIX append, in-place truncate, permission tightening.
    let tempPath = (tempRoot as NSString).appendingPathComponent("events.log")
    let writer = EventLogWriter(path: tempPath)
    writer.reset()

    var st1 = stat()
    expect(stat(tempPath, &st1) == 0, "Log file should exist after reset()")
    expect(filePermissions(tempPath) == 0o600,
           "Log file created by reset() must be 0600, got \(String(filePermissions(tempPath), radix: 8))")

    writer.appendLine("line-1 [✅硬件/放行] f41=0 f42=0")
    writer.appendLine("line-2 unicode=测试🚀")

    let content1 = (try? String(contentsOfFile: tempPath, encoding: .utf8)) ?? ""
    expect(content1 == "line-1 [✅硬件/放行] f41=0 f42=0\nline-2 unicode=测试🚀\n", "Unexpected appended content: \(content1)")

    writer.reset()
    var st2 = stat()
    expect(stat(tempPath, &st2) == 0, "Log file should still exist after second reset()")
    expect(st1.st_ino == st2.st_ino, "reset() must preserve inode (O_TRUNC)")

    let content2 = (try? String(contentsOfFile: tempPath, encoding: .utf8)) ?? "NONEMPTY"
    expect(content2.isEmpty, "Log file must be empty after reset()")

    writer.appendLineAsync("before reset")
    writer.reset()
    let records = (0..<1200).map { "记录 \($0) 🚀" }
    for line in records { writer.appendLineAsync(line) }
    writer.flush()
    let result = try? String(contentsOfFile: tempPath, encoding: .utf8)
    expect(result == records.joined(separator: "\n") + "\n", "All queued log records must survive flush in order")

    chmod(tempPath, 0o644)
    writer.appendLine("line-3")
    expect(filePermissions(tempPath) == 0o600, "appendLine() must tighten pre-existing file mode to 0600")
    chmod(tempPath, 0o644)
    writer.reset()
    expect(filePermissions(tempPath) == 0o600, "reset() must tighten pre-existing file mode to 0600")

    // 3) A symlink at the log path must never be followed (O_NOFOLLOW).
    let victimPath = (tempRoot as NSString).appendingPathComponent("victim.txt")
    let linkPath = (tempRoot as NSString).appendingPathComponent("link.log")
    FileManager.default.createFile(atPath: victimPath, contents: Data("victim".utf8))
    expect(symlink(victimPath, linkPath) == 0, "Failed to create test symlink")
    let linkWriter = EventLogWriter(path: linkPath)
    linkWriter.reset()
    linkWriter.appendLine("should-not-follow")
    let victimContent = (try? String(contentsOfFile: victimPath, encoding: .utf8)) ?? ""
    expect(victimContent == "victim", "EventLogWriter must not follow symlinks (victim changed: \(victimContent))")
    var lst = stat()
    expect(lstat(linkPath, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK, "Log path symlink should be left untouched")

    // 4) SKYPRO_E2E_TARGET_LOG override is honored and created with 0600.
    unsetenv("SKYPRO_E2E_TARGET_LOG")
    let envPath = (tempRoot as NSString).appendingPathComponent("env-override.log")
    setenv("SKYPRO_E2E_TARGET_LOG", envPath, 1)
    let envWriter = EventLogWriter()
    expect(envWriter.path == envPath, "SKYPRO_E2E_TARGET_LOG override should be honored, got \(envWriter.path)")
    envWriter.reset()
    expect(filePermissions(envPath) == 0o600, "Env override file must be created 0600")
    unsetenv("SKYPRO_E2E_TARGET_LOG")

    // 4b) Legacy SKYDRIVER_E2E_TARGET_LOG fallback is honored when SKYPRO var is unset.
    let legacyPath = (tempRoot as NSString).appendingPathComponent("legacy-override.log")
    setenv("SKYDRIVER_E2E_TARGET_LOG", legacyPath, 1)
    let legacyWriter = EventLogWriter()
    expect(legacyWriter.path == legacyPath,
           "SKYDRIVER_E2E_TARGET_LOG fallback should be honored, got \(legacyWriter.path)")
    legacyWriter.reset()
    expect(filePermissions(legacyPath) == 0o600, "Legacy env override file must be created 0600")

    // 4c) SKYPRO_E2E_TARGET_LOG takes precedence over the legacy variable.
    setenv("SKYPRO_E2E_TARGET_LOG", envPath, 1)
    let bothWriter = EventLogWriter()
    expect(bothWriter.path == envPath,
           "SKYPRO_E2E_TARGET_LOG should take precedence over legacy, got \(bothWriter.path)")

    // 4d) Explicit path argument takes precedence over both environment variables.
    let explicitPath = (tempRoot as NSString).appendingPathComponent("explicit-override.log")
    let explicitWriter = EventLogWriter(path: explicitPath)
    expect(explicitWriter.path == explicitPath,
           "Explicit path should take precedence over env vars, got \(explicitWriter.path)")
    explicitWriter.reset()
    expect(filePermissions(explicitPath) == 0o600, "Explicit override file must be created 0600")

    // 4e) Empty env values are ignored in favor of the next candidate/default.
    unsetenv("SKYPRO_E2E_TARGET_LOG")
    setenv("SKYDRIVER_E2E_TARGET_LOG", "", 1)
    setenv("HOME", (tempRoot as NSString).appendingPathComponent("empty-env-home"), 1)
    let emptyEnvWriter = EventLogWriter()
    expect(emptyEnvWriter.path.hasSuffix("/Library/Logs/SkyproTester/tester_events.log"),
           "Empty env values should fall back to default path, got \(emptyEnvWriter.path)")
    unsetenv("SKYDRIVER_E2E_TARGET_LOG")
    unsetenv("SKYPRO_E2E_TARGET_LOG")

    // 5) Default writer under an isolated HOME: directory 0700, file 0600, existing modes tightened.
    let fakeHome = (tempRoot as NSString).appendingPathComponent("home")
    setenv("HOME", fakeHome, 1)
    let expectedDir = (fakeHome as NSString).appendingPathComponent("Library/Logs/SkyproTester")
    let expectedPath = (expectedDir as NSString).appendingPathComponent("tester_events.log")
    let defaultWriter = EventLogWriter()
    expect(defaultWriter.path == expectedPath,
           "Default writer should resolve under HOME: \(defaultWriter.path) != \(expectedPath)")
    defaultWriter.reset()
    defaultWriter.appendLine("default-line")

    expect(isDirectory(expectedDir), "Default log directory should be created")
    expect(filePermissions(expectedDir) == 0o700,
           "Default log directory must be 0700, got \(String(filePermissions(expectedDir), radix: 8))")
    expect(stat(expectedPath, &st1) == 0, "Default log file should exist")
    expect(filePermissions(expectedPath) == 0o600,
           "Default log file must be 0600, got \(String(filePermissions(expectedPath), radix: 8))")

    chmod(expectedDir, 0o755)
    chmod(expectedPath, 0o644)
    defaultWriter.appendLine("default-line-2")
    expect(filePermissions(expectedDir) == 0o700, "Existing default log directory should be tightened to 0700")
    expect(filePermissions(expectedPath) == 0o600, "Existing default log file should be tightened to 0600")

    print("  [PASS] EventLogWriter private path, permissions, symlink & truncate assertions")
}

@main
struct ClassifierTestRunner {
    static func main() {
        print("Running SkyproTester unit tests...")
        runClassifierTests()
        runLogWriterTests()
        if failures > 0 {
            fputs("FAILED with \(failures) error(s)\n", stderr)
            exit(1)
        }
        print("ALL_TESTER_UNIT_TESTS_PASSED")
    }
}
