import Cocoa

// Exercise the actual text view offscreen. No monitor, application launch or clipboard access.
@main
struct LogDisplayTest {
    @MainActor
    static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("events.log")
        precondition(setenv("SKYPRO_E2E_TARGET_LOG", log.path, 1) == 0)
        let controller = AppDelegate()
        controller.buildUI()
        let view = controller.logTextView!
        precondition(!view.window!.isVisible)
        controller.onClearLogs()

        let lines = (0..<1200).map { index in
            "23:44:01.100 [测试日志 🟢] 第\(index)项  移动事件   坐标 (120,300)  显示性能采样  abcdefghijklmnopqrstuvwxyz 0123456789  来源 = 离线测试 Sample "
        }
        let start = ProcessInfo.processInfo.systemUptime
        for (index, line) in lines.enumerated() {
            controller.appendLogLine(line, color: index.isMultiple(of: 2) ? .green : .red)
            if index % 8 == 7 { controller.flushLogDisplay() }
        }
        let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
        precondition(view.string == lines.suffix(800).joined(separator: "\n") + "\n")
        let firstColor = view.textStorage!.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        precondition(firstColor == .green)
        print(String(format: "1,200 records in 150 UI batches: %.1f ms", ms))

        // Selection must survive incoming events. Jumping back trims by record, not newline.
        view.setSelectedRange(NSRange(location: 0, length: 5))
        controller.appendLogLine("first\nsecond 🚀", color: .blue)
        controller.flushLogDisplay()
        precondition(view.selectedRange() == NSRange(location: 0, length: 5))
        precondition(view.string.hasPrefix(lines[400]))
        view.setSelectedRange(NSRange(location: 0, length: 0))
        controller.onJumpLogToBottom()
        precondition(view.string == lines.suffix(799).joined(separator: "\n") + "\nfirst\nsecond 🚀\n")
        controller.logWriter.flush()
        let all = try String(contentsOf: log, encoding: .utf8)
        precondition(all == lines.joined(separator: "\n") + "\nfirst\nsecond 🚀\n")

        // Paused scrolling keeps more history. The jump action also flushes the final batch.
        let clip = view.enclosingScrollView!.contentView
        clip.scroll(to: NSPoint(x: 0, y: 2000))
        view.enclosingScrollView!.reflectScrolledClipView(clip)
        let paused = (0..<2220).map { "paused \($0) 🚀" }
        for line in paused { controller.appendLogLine(line, color: .blue) }
        controller.flushLogDisplay()
        precondition(view.string.hasPrefix(lines[421]))
        precondition(view.string.hasSuffix("paused 2219 🚀\n"))
        controller.appendLogLine("last", color: .green)
        controller.onJumpLogToBottom()
        precondition(view.string == paused.suffix(799).joined(separator: "\n") + "\nlast\n")

        // A pending timer must never put old records back after Clear.
        controller.appendLogLine("before clear", color: .red)
        controller.onClearLogs()
        controller.appendLogLine("after clear", color: .green)
        let deadline = Date(timeIntervalSinceNow: 1)
        while view.string.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(view.string == "after clear\n")
        controller.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        let final = try String(contentsOf: log, encoding: .utf8)
        precondition(final == "after clear\n")
        print("PASS log order, colors, selection, paused scroll, jump, trimming, reset and timed refresh")
    }
}
