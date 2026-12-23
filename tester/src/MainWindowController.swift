import Cocoa
import CoreGraphics
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    private var window: NSWindow!
    private var statusLabel: NSTextField!
    private var sharingBadge: NSTextField!
    private var toggleSharingButton: NSButton!
    private var shotButton: NSButton!
    private var simClickButton: NSButton!
    private var previewView: NSImageView!
    private var previewPlaceholder: NSTextField!
    private var previewZoomWindow: NSWindow?
    private var previewZoomImageView: NSImageView?

    // Verdict banner & stats
    private var verdictBanner: NSView!
    private var verdictTitleLabel: NSTextField!
    private var verdictDetailLabel: NSTextField!
    private var statsLabel: NSTextField!

    // Interactive test controls
    private var btnLike: NSButton!
    private var btnConfirm: NSButton!
    private var btnMenu: NSButton!
    private var clickPad: ClickTargetView!
    private var mockInputField: NSTextField!
    private var btnSend: NSButton!
    private var btnClearInput: NSButton!
    private var sentHistoryLabel: NSTextField!

    // Log controls & display
    private var ignoreMoveCheck: NSButton!
    private var hideUpCheck: NSButton!
    private var copyLogBtn: NSButton!
    private var clearLogBtn: NSButton!
    private var logScrollView: NSScrollView!
    private(set) var logTextView: NSTextView!
    private var scrollToBottomBtn: NSButton!

    // Runtime state
    let logWriter = EventLogWriter()
    private var localMonitor: Any?
    private var parentExitSource: DispatchSourceProcess?
    private var logScrollObservers: [NSObjectProtocol] = []
    private var shooting = false
    private var logPinnedToBottom = true
    private var isUserScrollingLog = false
    private var isProgrammaticLogScroll = false
    private var pendingUnreadLogs = 0

    private var likeCount = 0
    private var confirmCount = 0
    private var menuCount = 0
    private var sentCount = 0
    private var lastInputText = ""

    private var totalEvents = 0
    private var passEvents = 0
    private var syntheticEvents = 0
    private var noDeviceEvents = 0
    private var userDataEvents = 0
    private var nonEventActions = 0
    private let logFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private var pendingLogLines: [(String, NSColor)] = []
    private var logDisplayTimer: Timer?
    // NSTextStorage uses UTF-16 offsets. A record may itself contain line breaks.
    private var displayedLengths: [Int] = []
    private var logLineCount: Int { displayedLengths.count }
    private let maxLogLines = 800
    private let maxPausedLogLines = 3000

    private var lastPointerRecord: EventRecord?
    private var lastKeyRecord: EventRecord?
    private var lastModifierRecord: EventRecord?

    private let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()

    // MARK: - App Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        installParentLifecycleMonitor()
        setupMainMenu()
        buildUI()
        window.makeKeyAndOrderFront(nil)
        logWriter.reset()
        installEventMonitor()
        appendSystemLog("SkyproTester 已启动 | pid=\(getpid()) | 默认开启防截屏 (sharingType=none)")
        appendSystemLog("使用说明：保持本窗口开启，对比「关闭 Skypro」与「开启 Skypro」时的实测截屏与点击来源判定。")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func installParentLifecycleMonitor() {
        guard let pidStr = ProcessInfo.processInfo.environment["SKYPRO_PARENT_PID"],
              let parentPid = pid_t(pidStr), parentPid > 1 else {
            return
        }
        // If parent Skypro already died before launch finished, exit immediately.
        if Darwin.kill(parentPid, 0) != 0 && errno == ESRCH {
            NSApp.terminate(nil)
            return
        }
        let src = DispatchSource.makeProcessSource(identifier: parentPid, eventMask: .exit, queue: .main)
        src.setEventHandler {
            NSApp.terminate(nil)
        }
        src.resume()
        parentExitSource = src
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        parentExitSource?.cancel()
        parentExitSource = nil
        if let mon = localMonitor {
            NSEvent.removeMonitor(mon)
            localMonitor = nil
        }
        for obs in logScrollObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        logScrollObservers.removeAll()
        logDisplayTimer?.invalidate()
        logWriter.flush()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    // MARK: - Menu Setup (Cmd+C/V/A/X/Q)

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "退出 SkyproTester", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - UI Construction

    func buildUI() {
        let winW: CGFloat = 960
        let winH: CGFloat = 780
        window = NSWindow(
            contentRect: NSRect(x: 120, y: 80, width: winW, height: winH),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 860, height: 700)
        window.sharingType = .none
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.15, alpha: 1.0)

        let cv = NSView(frame: NSRect(x: 0, y: 0, width: winW, height: winH))
        window.contentView = cv

        // --- Row 1 (Top): Anti-Screenshot Status + Capture Comparison + Synthetic Click Self-Test ---
        let topCard = makeCard(frame: NSRect(x: 16, y: winH - 96, width: winW - 32, height: 80))
        topCard.autoresizingMask = [.width, .minYMargin]
        cv.addSubview(topCard)

        sharingBadge = makeBadge(frame: NSRect(x: 14, y: 44, width: 242, height: 24))
        topCard.addSubview(sharingBadge)

        toggleSharingButton = makeButton(
            title: "切换防截屏",
            frame: NSRect(x: 266, y: 42, width: 112, height: 28),
            action: #selector(toggleSharing),
            axID: "btn_toggle_sharing"
        )
        topCard.addSubview(toggleSharingButton)

        shotButton = makeButton(
            title: "📷 实测截屏对比",
            frame: NSRect(x: 386, y: 42, width: 146, height: 28),
            action: #selector(doCaptureWindowRect),
            axID: "btn_screenshot"
        )
        topCard.addSubview(shotButton)

        simClickButton = makeButton(
            title: "🤖 模拟软件点击",
            frame: NSRect(x: 540, y: 42, width: 146, height: 28),
            action: #selector(onSimulateSyntheticClick),
            axID: "btn_sim_click"
        )
        topCard.addSubview(simClickButton)

        statusLabel = makeLabel(
            text: "默认防截屏已开启（sharingType=none）— 开关 Skypro 后点「实测截屏」或「模拟软件点击」即时对比",
            frame: NSRect(x: 14, y: 12, width: 706, height: 20),
            size: 12,
            weight: .regular,
            color: NSColor(calibratedWhite: 0.78, alpha: 1.0)
        )
        topCard.addSubview(statusLabel)

        let previewBox = NSView(frame: NSRect(x: topCard.bounds.width - 190, y: 8, width: 176, height: 64))
        previewBox.autoresizingMask = [.minXMargin]
        previewBox.wantsLayer = true
        previewBox.layer?.cornerRadius = 6
        previewBox.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1.0).cgColor
        previewBox.layer?.borderWidth = 1
        previewBox.layer?.borderColor = NSColor(calibratedWhite: 0.28, alpha: 1.0).cgColor
        topCard.addSubview(previewBox)

        previewView = NSImageView(frame: previewBox.bounds.insetBy(dx: 2, dy: 2))
        previewView.imageScaling = .scaleProportionallyUpOrDown
        let clickGesture = NSClickGestureRecognizer(target: self, action: #selector(onClickPreview))
        previewView.addGestureRecognizer(clickGesture)
        previewBox.addSubview(previewView)

        previewPlaceholder = makeLabel(
            text: "实测截屏结果区",
            frame: NSRect(x: 0, y: 22, width: previewBox.bounds.width, height: 18),
            size: 11,
            weight: .medium,
            color: NSColor(calibratedWhite: 0.48, alpha: 1.0)
        )
        previewPlaceholder.alignment = .center
        previewBox.addSubview(previewPlaceholder)

        // --- Row 2: Live Source Verdict Banner ---
        verdictBanner = NSView(frame: NSRect(x: 16, y: winH - 170, width: winW - 32, height: 64))
        verdictBanner.autoresizingMask = [.width, .minYMargin]
        verdictBanner.wantsLayer = true
        verdictBanner.layer?.cornerRadius = 8
        verdictBanner.layer?.borderWidth = 1.4
        verdictBanner.layer?.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.14, blue: 0.19, alpha: 1.0).cgColor
        verdictBanner.layer?.borderColor = NSColor(calibratedWhite: 0.30, alpha: 1.0).cgColor
        cv.addSubview(verdictBanner)

        verdictTitleLabel = makeLabel(
            text: "等待点击或键盘事件 — 实时捕获来源软件名 / PID / f41 / f87 / f42 / f45",
            frame: NSRect(x: 14, y: 36, width: verdictBanner.bounds.width - 28, height: 20),
            size: 13.5,
            weight: .bold,
            color: .white
        )
        verdictBanner.addSubview(verdictTitleLabel)

        verdictDetailLabel = makeLabel(
            text: "原生硬件放行规则：f41 == 0 && f87 != 0 && f42 == 0（软件合成点击将暴露来源进程名与 PID）",
            frame: NSRect(x: 14, y: 12, width: verdictBanner.bounds.width - 28, height: 18),
            size: 11.5,
            weight: .regular,
            color: NSColor(calibratedWhite: 0.80, alpha: 1.0)
        )
        verdictBanner.addSubview(verdictDetailLabel)

        // --- Row 3: Interactive Buttons Row ---
        let btnRowY = winH - 216
        btnLike = makeButton(
            title: "👍 测试按钮A (0)",
            frame: NSRect(x: 16, y: btnRowY, width: 164, height: 34),
            action: #selector(onMockButton(_:)),
            axID: "btn_like"
        )
        btnLike.tag = 1
        btnLike.autoresizingMask = [.minYMargin]
        cv.addSubview(btnLike)

        btnConfirm = makeButton(
            title: "✅ 测试按钮B (0)",
            frame: NSRect(x: 192, y: btnRowY, width: 164, height: 34),
            action: #selector(onMockButton(_:)),
            axID: "btn_confirm"
        )
        btnConfirm.tag = 2
        btnConfirm.autoresizingMask = [.minYMargin]
        cv.addSubview(btnConfirm)

        btnMenu = makeButton(
            title: "⚙️ 测试按钮C (0)",
            frame: NSRect(x: 368, y: btnRowY, width: 164, height: 34),
            action: #selector(onMockButton(_:)),
            axID: "btn_menu"
        )
        btnMenu.tag = 3
        btnMenu.autoresizingMask = [.minYMargin]
        cv.addSubview(btnMenu)

        let resetTargetsBtn = makeButton(
            title: "重置控件计数",
            frame: NSRect(x: 544, y: btnRowY, width: 124, height: 34),
            action: #selector(onResetMockTargets),
            axID: "btn_reset_targets"
        )
        resetTargetsBtn.autoresizingMask = [.minYMargin]
        cv.addSubview(resetTargetsBtn)

        statsLabel = makeLabel(
            text: "",
            frame: NSRect(x: 680, y: btnRowY + 7, width: winW - 696, height: 20),
            size: 11,
            weight: .medium,
            color: NSColor(calibratedWhite: 0.78, alpha: 1.0)
        )
        statsLabel.alignment = .right
        statsLabel.autoresizingMask = [.width, .minYMargin]
        cv.addSubview(statsLabel)

        // --- Row 4: Click Target Pad ---
        clickPad = ClickTargetView(frame: NSRect(x: 16, y: winH - 352, width: winW - 32, height: 124))
        clickPad.autoresizingMask = [.width, .minYMargin]
        cv.addSubview(clickPad)

        // --- Row 5: Mock Text Input & Send ---
        let inputRowY = winH - 404
        let inputPrompt = makeLabel(
            text: "测试输入框:",
            frame: NSRect(x: 16, y: inputRowY + 7, width: 78, height: 20),
            size: 12,
            weight: .semibold,
            color: NSColor(calibratedWhite: 0.88, alpha: 1.0)
        )
        inputPrompt.autoresizingMask = [.minYMargin]
        cv.addSubview(inputPrompt)

        mockInputField = NSTextField(frame: NSRect(x: 98, y: inputRowY + 3, width: 410, height: 28))
        mockInputField.placeholderString = "点击聚焦后打字 / 中文 / Emoji / Cmd+V，回车或点发送"
        mockInputField.font = NSFont.systemFont(ofSize: 13)
        mockInputField.delegate = self
        mockInputField.setAccessibilityIdentifier("mock_input")
        mockInputField.autoresizingMask = [.minYMargin]
        cv.addSubview(mockInputField)

        btnSend = makeButton(
            title: "💬 发送",
            frame: NSRect(x: 518, y: inputRowY + 2, width: 92, height: 30),
            action: #selector(onSendMessage),
            axID: "btn_send"
        )
        btnSend.autoresizingMask = [.minYMargin]
        cv.addSubview(btnSend)

        btnClearInput = makeButton(
            title: "清空输入",
            frame: NSRect(x: 618, y: inputRowY + 2, width: 92, height: 30),
            action: #selector(onClearInput),
            axID: "btn_clear_input"
        )
        btnClearInput.autoresizingMask = [.minYMargin]
        cv.addSubview(btnClearInput)

        sentHistoryLabel = makeLabel(
            text: "最近发送：(无)",
            frame: NSRect(x: 722, y: inputRowY + 7, width: winW - 738, height: 20),
            size: 11.5,
            weight: .regular,
            color: NSColor(calibratedRed: 0.56, green: 0.84, blue: 1.0, alpha: 1.0)
        )
        sentHistoryLabel.lineBreakMode = .byTruncatingTail
        sentHistoryLabel.autoresizingMask = [.width, .minYMargin]
        cv.addSubview(sentHistoryLabel)

        // --- Row 6: Log Toolbar ---
        let toolbarY = winH - 442
        let logHeader = makeLabel(
            text: "实时输入来源日志（点击软件 PID / 硬件设备 ID 实时捕获）",
            frame: NSRect(x: 16, y: toolbarY + 5, width: 450, height: 18),
            size: 11.5,
            weight: .semibold,
            color: NSColor(calibratedWhite: 0.72, alpha: 1.0)
        )
        logHeader.autoresizingMask = [.minYMargin]
        cv.addSubview(logHeader)

        ignoreMoveCheck = NSButton(checkboxWithTitle: "忽略鼠标移动", target: self, action: #selector(onIgnoreMoveToggled))
        ignoreMoveCheck.frame = NSRect(x: 472, y: toolbarY + 4, width: 112, height: 20)
        ignoreMoveCheck.state = .off
        ignoreMoveCheck.autoresizingMask = [.minYMargin]
        cv.addSubview(ignoreMoveCheck)

        hideUpCheck = NSButton(checkboxWithTitle: "隐藏 Up 事件", target: nil, action: nil)
        hideUpCheck.frame = NSRect(x: 590, y: toolbarY + 4, width: 112, height: 20)
        hideUpCheck.state = .off
        hideUpCheck.autoresizingMask = [.minYMargin]
        cv.addSubview(hideUpCheck)

        copyLogBtn = makeButton(
            title: "复制日志",
            frame: NSRect(x: winW - 216, y: toolbarY, width: 96, height: 28),
            action: #selector(onCopyLogs),
            axID: "btn_copy_log"
        )
        copyLogBtn.autoresizingMask = [.minXMargin, .minYMargin]
        cv.addSubview(copyLogBtn)

        clearLogBtn = makeButton(
            title: "清空日志",
            frame: NSRect(x: winW - 112, y: toolbarY, width: 96, height: 28),
            action: #selector(onClearLogs),
            axID: "btn_clear_log"
        )
        clearLogBtn.autoresizingMask = [.minXMargin, .minYMargin]
        cv.addSubview(clearLogBtn)

        // --- Row 7: Scrolling Event Log ---
        let logH = toolbarY - 22
        logScrollView = NSScrollView(frame: NSRect(x: 16, y: 16, width: winW - 32, height: logH))
        logScrollView.hasVerticalScroller = true
        logScrollView.hasHorizontalScroller = true
        logScrollView.borderType = .bezelBorder
        logScrollView.autoresizingMask = [.width, .height]

        logTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: logScrollView.contentSize.width, height: logScrollView.contentSize.height))
        logTextView.isEditable = false
        logTextView.isSelectable = true
        logTextView.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0)
        logTextView.font = logFont
        logTextView.textContainerInset = NSSize(width: 8, height: 8)
        logTextView.isHorizontallyResizable = true
        logTextView.textContainer?.widthTracksTextView = false
        logTextView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // Evicting the first record must not re-typeset hundreds of offscreen rows.
        logTextView.layoutManager?.allowsNonContiguousLayout = true
        logScrollView.documentView = logTextView
        cv.addSubview(logScrollView)

        // Floating "Jump to Bottom" pill shown only when user scrolls up to inspect/copy logs
        scrollToBottomBtn = NSButton(title: "↓ 回到底部", target: self, action: #selector(onJumpLogToBottom))
        scrollToBottomBtn.frame = NSRect(x: winW - 178, y: 34, width: 146, height: 26)
        scrollToBottomBtn.bezelStyle = .rounded
        scrollToBottomBtn.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        scrollToBottomBtn.autoresizingMask = [.minXMargin, .maxYMargin]
        scrollToBottomBtn.isHidden = true
        cv.addSubview(scrollToBottomBtn)

        installLogScrollObservers()

        updateSharingDisplay()
        updateStatsLabel()
    }

    private func installLogScrollObservers() {
        logScrollView.contentView.postsBoundsChangedNotifications = true
        let nc = NotificationCenter.default
        // Use queue: nil (synchronous delivery on posting main thread) so isProgrammaticLogScroll
        // guards every bounds change generated by append/trim/scrollToEndOfDocument cleanly.
        let boundsObs = nc.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: logScrollView.contentView,
            queue: nil
        ) { [weak self] _ in
            self?.handleLogScrollBoundsChanged()
        }
        let startObs = nc.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: logScrollView,
            queue: nil
        ) { [weak self] _ in
            self?.isUserScrollingLog = true
        }
        let endObs = nc.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: logScrollView,
            queue: nil
        ) { [weak self] _ in
            guard let self = self else { return }
            self.isUserScrollingLog = false
            self.handleLogScrollBoundsChanged()
        }
        logScrollObservers = [boundsObs, startObs, endObs]
    }

    private func isLogScrolledNearBottom() -> Bool {
        let clip = logScrollView.contentView
        guard let doc = logScrollView.documentView else { return true }
        let docH = doc.bounds.height
        let visH = clip.bounds.height
        if docH <= visH + 2.0 { return true }
        let visMaxY = clip.bounds.origin.y + visH
        return (docH - visMaxY) <= 24.0
    }

    private func updateScrollToBottomButton() {
        if logPinnedToBottom {
            pendingUnreadLogs = 0
            scrollToBottomBtn.isHidden = true
        } else {
            scrollToBottomBtn.title = pendingUnreadLogs > 0
                ? "↓ 回到底部 (+\(pendingUnreadLogs))"
                : "↓ 回到底部"
            scrollToBottomBtn.isHidden = false
        }
    }

    private func handleLogScrollBoundsChanged() {
        guard !isProgrammaticLogScroll else { return }
        let atBottom = isLogScrolledNearBottom()
        if atBottom {
            logPinnedToBottom = true
            pendingUnreadLogs = 0
            trimExcessLogLinesIfAllowed(limit: maxLogLines, preserveScrollPosition: false)
        } else {
            logPinnedToBottom = false
        }
        updateScrollToBottomButton()
    }

    private func scrollLogToBottomProgrammatically() {
        let prevProg = isProgrammaticLogScroll
        isProgrammaticLogScroll = true
        defer { isProgrammaticLogScroll = prevProg }
        let end = logTextView.textStorage?.length ?? 0
        if end > 0 {
            logTextView.layoutManager?.ensureLayout(forCharacterRange: NSRange(location: end - 1, length: 1))
        }
        logTextView.scrollRangeToVisible(NSRange(location: end, length: 0))
    }

    @objc func onJumpLogToBottom() {
        flushLogDisplay()
        logPinnedToBottom = true
        isUserScrollingLog = false
        pendingUnreadLogs = 0
        trimExcessLogLinesIfAllowed(limit: maxLogLines, preserveScrollPosition: false)
        scrollLogToBottomProgrammatically()
        updateScrollToBottomButton()
    }

    private func trimExcessLogLinesIfAllowed(limit: Int, preserveScrollPosition: Bool) {
        guard logTextView.selectedRange().length == 0,
              let storage = logTextView.textStorage else { return }
        guard logLineCount > limit else { return }
        let prevProg = isProgrammaticLogScroll
        isProgrammaticLogScroll = true
        let clip = logScrollView.contentView
        let oldOrigin = clip.bounds.origin
        let oldDocH = logScrollView.documentView?.bounds.height ?? 0
        let excess = logLineCount - limit
        let prefixLength = displayedLengths.prefix(excess).reduce(0, +)
        displayedLengths.removeFirst(excess)
        storage.deleteCharacters(in: NSRange(location: 0, length: prefixLength))
        if preserveScrollPosition {
            if let lm = logTextView.layoutManager, let tc = logTextView.textContainer {
                lm.ensureLayout(for: tc)
            }
            let newDocH = logScrollView.documentView?.bounds.height ?? oldDocH
            let delta = oldDocH - newDocH
            if delta > 0 {
                let adjustedY = max(0, oldOrigin.y - delta)
                clip.setBoundsOrigin(NSPoint(x: oldOrigin.x, y: adjustedY))
                logScrollView.reflectScrolledClipView(clip)
            }
        }
        isProgrammaticLogScroll = prevProg
    }

    private func makeCard(frame: NSRect) -> NSView {
        let v = NSView(frame: frame)
        v.wantsLayer = true
        v.layer?.cornerRadius = 8
        v.layer?.backgroundColor = NSColor(calibratedRed: 0.15, green: 0.17, blue: 0.21, alpha: 1.0).cgColor
        v.layer?.borderWidth = 1
        v.layer?.borderColor = NSColor(calibratedWhite: 0.24, alpha: 1.0).cgColor
        return v
    }

    private func makeBadge(frame: NSRect) -> NSTextField {
        let tf = NSTextField(labelWithString: "")
        tf.frame = frame
        tf.font = NSFont.systemFont(ofSize: 12, weight: .bold)
        tf.alignment = .center
        tf.wantsLayer = true
        tf.layer?.cornerRadius = 5
        tf.layer?.masksToBounds = true
        return tf
    }

    private func makeButton(title: String, frame: NSRect, action: Selector, axID: String) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.frame = frame
        b.bezelStyle = .rounded
        b.setAccessibilityIdentifier(axID)
        return b
    }

    private func makeLabel(text: String, frame: NSRect, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let tf = NSTextField(labelWithString: text)
        tf.frame = frame
        tf.font = NSFont.systemFont(ofSize: size, weight: weight)
        tf.textColor = color
        return tf
    }

    // MARK: - Window Sharing Display

    private func updateSharingDisplay() {
        switch window.sharingType {
        case .none:
            window.title = "SkyproTester [防截屏开启 · sharingType=none]"
            sharingBadge.stringValue = "🛡 防截屏开启 (sharingType = none)"
            sharingBadge.textColor = .white
            sharingBadge.layer?.backgroundColor = NSColor(calibratedRed: 0.78, green: 0.22, blue: 0.22, alpha: 1.0).cgColor
        case .readOnly:
            window.title = "SkyproTester [允许截屏 · sharingType=readOnly]"
            sharingBadge.stringValue = "✅ 允许截屏 (sharingType = readOnly)"
            sharingBadge.textColor = .white
            sharingBadge.layer?.backgroundColor = NSColor(calibratedRed: 0.16, green: 0.56, blue: 0.30, alpha: 1.0).cgColor
        default:
            window.title = "SkyproTester [可截屏 · sharingType=\(window.sharingType.rawValue)]"
            sharingBadge.stringValue = "✅ 允许截屏 (sharingType = \(window.sharingType.rawValue))"
            sharingBadge.textColor = .white
            sharingBadge.layer?.backgroundColor = NSColor(calibratedRed: 0.16, green: 0.56, blue: 0.30, alpha: 1.0).cgColor
        }
    }

    // MARK: - Event Monitoring

    private func installEventMonitor() {
        if let existing = localMonitor {
            NSEvent.removeMonitor(existing)
            localMonitor = nil
        }
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseUp,
            .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp,
            .mouseMoved,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .scrollWheel,
            .keyDown, .keyUp, .flagsChanged,
            .systemDefined
        ]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.inspectIncomingEvent(event)
            return event
        }
    }

    @objc private func onIgnoreMoveToggled() {
        installEventMonitor()
    }

    private func inspectIncomingEvent(_ event: NSEvent) {
        let t = event.type
        let isMoveOrDrag = (
            t == .mouseMoved || t == .leftMouseDragged ||
            t == .rightMouseDragged || t == .otherMouseDragged
        )
        if isMoveOrDrag && ignoreMoveCheck.state == .on {
            return
        }
        let isUp = (t == .leftMouseUp || t == .rightMouseUp || t == .otherMouseUp || t == .keyUp)
        if isUp && hideUpCheck.state == .on {
            return
        }
        if t == .scrollWheel && abs(event.scrollingDeltaY) < 0.01 && abs(event.scrollingDeltaX) < 0.01 {
            return
        }

        let isMouseLike = (
            t == .leftMouseDown || t == .leftMouseUp ||
            t == .rightMouseDown || t == .rightMouseUp ||
            t == .otherMouseDown || t == .otherMouseUp ||
            t == .scrollWheel || t == .mouseMoved ||
            t == .leftMouseDragged || t == .rightMouseDragged || t == .otherMouseDragged
        )
        if isMouseLike {
            guard event.window === self.window else { return }
        } else {
            if let ew = event.window {
                guard ew === self.window else { return }
            } else {
                guard self.window.isKeyWindow else { return }
            }
        }

        guard let cg = event.cgEvent else { return }

        let f41 = EventFieldID.integerValue(cg, field: EventFieldID.sourceUnixProcessID)
        let f42 = EventFieldID.integerValue(cg, field: EventFieldID.sourceUserData)
        let f45 = EventFieldID.integerValue(cg, field: EventFieldID.sourceStateID)
        let f87 = EventFieldID.integerValue(cg, field: EventFieldID.hidDeviceID)
        let f7  = EventFieldID.integerValue(cg, field: EventFieldID.mouseSubtype)
        let cgType = cg.type.rawValue
        let scrPt = cg.location
        let winPt = event.locationInWindow

        let isMouse: Bool
        let isPrimaryEventType: Bool
        let eventName: String
        var keyDesc = ""

        switch t {
        case .leftMouseDown:
            isMouse = true; isPrimaryEventType = true
            eventName = event.clickCount >= 2 ? "LeftDown(\(event.clickCount)x)" : "LeftDown"
        case .leftMouseUp:
            isMouse = true; isPrimaryEventType = true
            eventName = "LeftUp"
        case .rightMouseDown:
            isMouse = true; isPrimaryEventType = true
            eventName = "RightDown"
        case .rightMouseUp:
            isMouse = true; isPrimaryEventType = true
            eventName = "RightUp"
        case .otherMouseDown:
            isMouse = true; isPrimaryEventType = true
            eventName = "OtherDown(\(event.buttonNumber))"
        case .otherMouseUp:
            isMouse = true; isPrimaryEventType = true
            eventName = "OtherUp(\(event.buttonNumber))"
        case .keyDown:
            isMouse = false; isPrimaryEventType = true
            eventName = event.isARepeat ? "KeyDown(rep)" : "KeyDown"
            keyDesc = formatKeyDescription(event)
        case .keyUp:
            isMouse = false; isPrimaryEventType = true
            eventName = "KeyUp"
            keyDesc = formatKeyDescription(event)
        case .flagsChanged:
            isMouse = false; isPrimaryEventType = false
            eventName = "FlagsChanged"
            keyDesc = "code=\(event.keyCode)"
        case .scrollWheel:
            isMouse = true; isPrimaryEventType = false
            if abs(event.scrollingDeltaX) >= 0.01 {
                eventName = String(format: "Scroll(dy=%.1f,dx=%.1f)", event.scrollingDeltaY, event.scrollingDeltaX)
            } else {
                eventName = String(format: "Scroll(dy=%.1f)", event.scrollingDeltaY)
            }
        case .mouseMoved:
            isMouse = true; isPrimaryEventType = false
            eventName = "MouseMoved"
        case .leftMouseDragged:
            isMouse = true; isPrimaryEventType = false
            eventName = "LeftDrag"
        case .rightMouseDragged:
            isMouse = true; isPrimaryEventType = false
            eventName = "RightDrag"
        case .otherMouseDragged:
            isMouse = true; isPrimaryEventType = false
            eventName = "OtherDrag"
        case .systemDefined:
            isMouse = false; isPrimaryEventType = false
            eventName = "SystemDefined"
            keyDesc = "subtype=\(event.subtype.rawValue)"
        default:
            isMouse = false; isPrimaryEventType = false
            eventName = "Event(\(t.rawValue))"
        }

        let targetName = isMouse ? identifyMouseTarget(winPoint: winPt) : identifyKeyboardTarget()
        let cls = EventClassifier.classify(f41: f41, f87: f87, f42: f42, isPrimaryEventType: isPrimaryEventType)

        let now = CFAbsoluteTimeGetCurrent()
        let timeStr = timeFormatter.string(from: Date())
        let rec = EventRecord(
            timestamp: now,
            timeText: timeStr,
            verdict: cls.verdict,
            eventName: eventName,
            cgType: cgType,
            targetName: targetName,
            winPoint: winPt,
            screenPoint: scrPt,
            f41: f41,
            sourceLabel: cls.sourceLabel,
            f87: f87,
            f45: f45,
            f42: f42,
            f7: f7,
            isMouse: isMouse,
            keyDesc: keyDesc,
            sourceVerdict: cls.sourceVerdict
        )

        if t == .leftMouseDown || t == .rightMouseDown || t == .otherMouseDown {
            lastPointerRecord = rec
            if let cv = window.contentView {
                let ptInPad = clickPad.convert(winPt, from: cv)
                if clickPad.bounds.contains(ptInPad) {
                    let f87Hex = EventClassifier.formatDeviceID(f87)
                    let padSummary = String(
                        format: "%@ (%.0f,%.0f) | %@ | 来源=%@ | f41=%lld f87=%@",
                        eventName, ptInPad.x, ptInPad.y, cls.verdict.tag, cls.sourceLabel, f41, f87Hex
                    )
                    clickPad.recordHit(pointInSelf: ptInPad, verdict: cls.verdict, summary: padSummary)
                }
            }
        } else if t == .keyDown {
            lastKeyRecord = rec
        } else if t == .flagsChanged {
            lastModifierRecord = rec
        }

        totalEvents += 1
        switch cls.verdict {
        case .hardwarePass:       passEvents += 1
        case .syntheticPid:       syntheticEvents += 1
        case .suspiciousNoDevice: noDeviceEvents += 1
        case .suspiciousUserData: userDataEvents += 1
        case .nonEventAction:     nonEventActions += 1
        case .neutralInfo:        break
        }
        let f87Hex = EventClassifier.formatDeviceID(f87)
        let f42Text = EventClassifier.formatUserData(f42)
        updateVerdictBanner(rec, device: f87Hex, userData: f42Text)
        let posOrKey: String
        if isMouse {
            posOrKey = String(format: "win(%.0f,%.0f) scr(%.0f,%.0f)", winPt.x, winPt.y, scrPt.x, scrPt.y)
        } else {
            posOrKey = "key=\(keyDesc)"
        }
        let extraMouse = isMouse ? " f7=\(f7)" : ""
        let line = "\(timeStr) [\(cls.verdict.tag)] \(pad(eventName, 14)) @\(pad(targetName, 12)) \(pad(posOrKey, 27)) | 来源=\(pad(cls.sourceLabel, 22)) | f41=\(f41) f87=\(f87Hex) f45=\(f45) f42=\(f42Text)\(extraMouse) | 判定:\(cls.sourceVerdict)"
        appendLogLine(line, color: cls.verdict.logColor)
    }

    private func formatKeyDescription(_ event: NSEvent) -> String {
        var mods = ""
        let flags = event.modifierFlags
        if flags.contains(.command) { mods += "⌘" }
        if flags.contains(.control) { mods += "⌃" }
        if flags.contains(.option)  { mods += "⌥" }
        if flags.contains(.shift)   { mods += "⇧" }

        let ch: String
        switch event.keyCode {
        case 36, 76: ch = "Enter"
        case 48: ch = "Tab"
        case 49: ch = "Space"
        case 51: ch = "Backspace"
        case 53: ch = "Esc"
        case 123: ch = "←"
        case 124: ch = "→"
        case 125: ch = "↓"
        case 126: ch = "↑"
        default:
            let raw = (event.characters?.isEmpty == false) ? event.characters : event.charactersIgnoringModifiers
            if let s = raw, !s.isEmpty {
                let clean = s
                    .replacingOccurrences(of: "\r", with: "\\r")
                    .replacingOccurrences(of: "\n", with: "\\n")
                    .replacingOccurrences(of: "\t", with: "\\t")
                ch = "\"\(clean)\""
            } else {
                ch = "code(\(event.keyCode))"
            }
        }
        return "\(mods)\(ch)(kc=\(event.keyCode))"
    }

    private func identifyMouseTarget(winPoint: NSPoint) -> String {
        guard let cv = window.contentView else { return "主窗口" }
        if winPoint.x < 0 || winPoint.x > cv.bounds.width || winPoint.y < 0 {
            return "窗口边缘"
        }
        if winPoint.y > cv.bounds.height {
            return "窗口标题栏"
        }
        if btnLike.frame.contains(winPoint) { return "按钮A" }
        if btnConfirm.frame.contains(winPoint) { return "按钮B" }
        if btnMenu.frame.contains(winPoint) { return "按钮C" }
        if clickPad.frame.contains(winPoint) { return "点击靶区" }
        if mockInputField.frame.contains(winPoint) { return "测试输入框" }
        if btnSend.frame.contains(winPoint) { return "发送按钮" }
        if btnClearInput.frame.contains(winPoint) { return "清空输入" }
        if clearLogBtn.frame.contains(winPoint) { return "清空日志" }
        if copyLogBtn.frame.contains(winPoint) { return "复制日志" }
        if logScrollView.frame.contains(winPoint) { return "日志窗口" }
        return "主窗口"
    }

    private func identifyKeyboardTarget() -> String {
        if let first = window.firstResponder {
            if first === mockInputField || first === mockInputField.currentEditor() {
                return "测试输入框"
            }
        }
        return "主窗口"
    }

    // MARK: - Banner & Counters

    private func updateVerdictBanner(_ rec: EventRecord, device: String, userData: String) {
        let title = "[\(rec.verdict.tag)] \(rec.eventName) @ \(rec.targetName) — \(rec.sourceVerdict)"
        let detail = "来源=\(rec.sourceLabel) | f41=\(rec.f41) | f87=\(device) | f45=\(ProcessResolver.stateIDDescription(rec.f45)) | f42=\(userData)"
        guard title != verdictTitleLabel.stringValue || detail != verdictDetailLabel.stringValue else { return }
        updateBannerForAction(title: title, detail: detail, verdict: rec.verdict)
    }

    private func updateBannerForAction(title: String, detail: String, verdict: EventVerdict) {
        verdictBanner.layer?.backgroundColor = verdict.bannerBgColor.cgColor
        verdictBanner.layer?.borderColor = verdict.bannerBorderColor.cgColor
        verdictTitleLabel.stringValue = title
        verdictDetailLabel.stringValue = detail
    }

    private func updateStatsLabel() {
        statsLabel.stringValue = "总:\(totalEvents) 放行:\(passEvents) 合成:\(syntheticEvents) 无f87:\(noDeviceEvents) 带f42:\(userDataEvents) 无事件:\(nonEventActions)"
    }

    private func recentTriggerContext(allowKeyboard: Bool) -> (verdict: EventVerdict, summary: String, isAxSuspected: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        if let p = lastPointerRecord, now - p.timestamp < 0.8 {
            return (p.verdict, "\(p.eventName) ← \(p.sourceLabel)", false)
        }
        if allowKeyboard, let k = lastKeyRecord, now - k.timestamp < 0.8 {
            return (k.verdict, "\(k.eventName) \(k.keyDesc) ← \(k.sourceLabel)", false)
        }
        return (.nonEventAction, "AX/无事件（未检测到前置键鼠 CGEvent）", true)
    }

    // MARK: - Interactive Control Actions

    @objc private func onMockButton(_ sender: NSButton) {
        let name: String
        switch sender.tag {
        case 1:
            likeCount += 1
            sender.title = "👍 测试按钮A (\(likeCount))"
            name = "按钮A"
        case 2:
            confirmCount += 1
            sender.title = "✅ 测试按钮B (\(confirmCount))"
            name = "按钮B"
        case 3:
            menuCount += 1
            sender.title = "⚙️ 测试按钮C (\(menuCount))"
            name = "按钮C"
        default:
            name = "未知按钮(tag=\(sender.tag))"
        }

        let ctx = recentTriggerContext(allowKeyboard: true)
        if ctx.isAxSuspected {
            nonEventActions += 1
            totalEvents += 1
            updateStatsLabel()
            updateBannerForAction(
                title: "⚡ 无事件控件触发：\(name)",
                detail: "未检测到前置键鼠 CGEvent — 疑似通过 AXUIElement(AXPress) 直接触发",
                verdict: .nonEventAction
            )
        }

        let timeStr = timeFormatter.string(from: Date())
        appendLogLine("\(timeStr) [🎯控件触发] \(name) | 触发方式=\(ctx.summary)", color: ctx.verdict.logColor)
        statusLabel.stringValue = "触发 \(name) — \(ctx.summary)"
    }

    @objc private func onResetMockTargets() {
        likeCount = 0
        confirmCount = 0
        menuCount = 0
        sentCount = 0
        btnLike.title = "👍 测试按钮A (0)"
        btnConfirm.title = "✅ 测试按钮B (0)"
        btnMenu.title = "⚙️ 测试按钮C (0)"
        sentHistoryLabel.stringValue = "最近发送：(无)"
        clickPad.clearMarkers()
        appendSystemLog("已重置全部按钮计数与点击靶区")
    }

    @objc private func onSendMessage() {
        let msg = mockInputField.stringValue
        sentCount += 1
        let ctx = recentTriggerContext(allowKeyboard: true)
        let timeStr = timeFormatter.string(from: Date())
        appendLogLine("\(timeStr) [💬模拟发送] #\(sentCount) 内容=\"\(msg)\" | 触发方式=\(ctx.summary)", color: ctx.verdict.logColor)
        sentHistoryLabel.stringValue = "最近发送(#\(sentCount))：\(msg.isEmpty ? "(空)" : msg)"
        statusLabel.stringValue = "模拟发送 #\(sentCount)：\"\(msg)\""
        mockInputField.stringValue = ""
        lastInputText = ""
    }

    @objc private func onClearInput() {
        mockInputField.stringValue = ""
        lastInputText = ""
        statusLabel.stringValue = "已清空测试输入框"
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        let ctx = recentTriggerContext(allowKeyboard: true)
        let timeStr = timeFormatter.string(from: Date())
        appendLogLine("\(timeStr) [📝聚焦输入] 测试输入框获得焦点 | 触发方式=\(ctx.summary)", color: ctx.verdict.logColor)
    }

    func controlTextDidChange(_ obj: Notification) {
        let cur = mockInputField.stringValue
        let delta = cur.count - lastInputText.count
        lastInputText = cur

        let now = CFAbsoluteTimeGetCurrent()
        let method: String
        let color: NSColor
        if let k = lastKeyRecord, now - k.timestamp < 0.8 {
            method = "键盘输入 ← \(k.sourceLabel)"
            color = k.verdict.logColor
        } else if let m = lastModifierRecord, now - m.timestamp < 0.35, lastKeyRecord != nil {
            method = "输入法上屏/切换(\(m.keyDesc)) ← \(m.sourceLabel)"
            color = m.verdict.logColor
        } else if let p = lastPointerRecord, now - p.timestamp < 0.8 {
            method = "鼠标粘贴/拖拽 ← \(p.sourceLabel)"
            color = NSColor(calibratedRed: 0.98, green: 0.82, blue: 0.38, alpha: 1.0)
        } else {
            nonEventActions += 1
            totalEvents += 1
            updateStatsLabel()
            method = "AX/无事件（未检测到前置键鼠 CGEvent，疑似 AXSetValue 直接注入）"
            color = EventVerdict.nonEventAction.logColor
            updateBannerForAction(
                title: "⚡ 无事件文本写入：输入框变为 \"\(cur)\"",
                detail: "未检测到前置键鼠 CGEvent → 疑似通过 AXUIElement(AXSetValue) 或程序直接修改",
                verdict: .nonEventAction
            )
        }

        let timeStr = timeFormatter.string(from: Date())
        let sign = delta >= 0 ? "+\(delta)" : "\(delta)"
        appendLogLine("\(timeStr) [⌨️输入变更] 文本=\"\(cur)\" (Δ=\(sign)字) | 方式=\(method)", color: color)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            onSendMessage()
            return true
        }
        return false
    }

    // MARK: - Skypro Control Socket Bridge (Zero Extra TCC Permissions Needed)

    private func resolveSkyproSocketPath() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["SKYPRO_CONTROL_SOCK"],
           !env.isEmpty, fm.fileExists(atPath: env) {
            return env
        }
        if let saved = UserDefaults(suiteName: "com.skypro.app")?.string(forKey: "SDControlSocketPath"),
           !saved.isEmpty, fm.fileExists(atPath: saved) {
            return saved
        }
        return nil
    }

    private func sendSkyproCommand(_ payload: [String: Any]) -> [String: Any]? {
        guard let sockPath = resolveSkyproSocketPath(),
              let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return nil
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = withUnsafePointer(to: &noSigPipe) { ptr in
            Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, ptr, socklen_t(MemoryLayout<Int32>.size))
        }
        var tv = timeval(tv_sec: 4, tv_usec: 0)
        _ = withUnsafePointer(to: &tv) { ptr in
            Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &tv) { ptr in
            Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(sockPath.utf8)
        let maxPath = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard utf8.count <= maxPath else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<utf8.count {
                raw[i] = utf8[i]
            }
            raw[utf8.count] = 0
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, addrLen)
            }
        }
        guard connRc == 0 else { return nil }

        var wire = jsonData
        wire.append(0x0A) // '\n'
        let sentOK = wire.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var total = 0
            while total < raw.count {
                let n = Darwin.write(fd, base.advanced(by: total), raw.count - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                total += n
            }
            return true
        }
        guard sentOK else { return nil }

        var replyData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while replyData.count < 65536 {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            replyData.append(buf, count: n)
            if buf[0..<n].contains(0x0A) { break }
        }
        guard !replyData.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: replyData, options: []),
              let dict = obj as? [String: Any] else {
            return nil
        }
        return dict
    }

    // MARK: - Anti-Screenshot Comparison & Synthetic Click Self-Test

    @objc private func toggleSharing() {
        window.sharingType = (window.sharingType == .none) ? .readOnly : .none
        updateSharingDisplay()
        statusLabel.stringValue = "当前 sharingType = \(window.sharingType == .none ? "none (防截屏)" : "readOnly (允许截屏)")"
        appendSystemLog("切换窗口 sharingType → \(window.sharingType == .none ? "none (防截屏开)" : "readOnly (可截屏)")")
    }

    @objc private func doCaptureWindowRect() {
        guard !shooting else { return }
        shooting = true
        shotButton.isEnabled = false

        // Keep window.sharingType UNCHANGED (none) so the capture genuinely tests Skypro's mirror!
        let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main
        let primaryH = primaryScreen?.frame.height ?? 967.0
        let wf = window.frame
        let cgX = Int(round(wf.origin.x))
        let cgY = Int(round(primaryH - (wf.origin.y + wf.size.height)))
        let cgW = max(1, Int(round(wf.size.width)))
        let cgH = max(1, Int(round(wf.size.height)))
        let rectArg = "\(cgX),\(cgY),\(cgW),\(cgH)"
        let sharingDesc = (window.sharingType == .none) ? "none" : "readOnly"

        statusLabel.stringValue = "正在实测截取本窗口区域 (\(rectArg))，不关闭防截屏…"
        appendSystemLog("开始实测截屏对比：保持 sharingType=\(sharingDesc)，区域=\(rectArg)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            // 1) Prefer Skypro's control socket so SkyproTester needs ZERO separate Screen Recording permission.
            var shotPath: String?
            var viaSkypro = false
            var mirrorState: Int?
            if let reply = self.sendSkyproCommand(["cmd": "screenshot", "rect": rectArg]),
               (reply["ok"] as? Bool) == true,
               let p = reply["path"] as? String {
                shotPath = p
                viaSkypro = true
                mirrorState = (reply["mirror"] as? NSNumber)?.intValue
            } else {
                // 2) Fallback for standalone launch when Skypro is not running.
                let fallbackPath = FileManager.default.temporaryDirectory
                    .appendingPathComponent("skypro_tester_shot_\(UUID().uuidString).png").path
                try? FileManager.default.removeItem(atPath: fallbackPath)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "-R", rectArg, fallbackPath]
                do {
                    try p.run()
                    p.waitUntilExit()
                    if p.terminationStatus == 0 {
                        shotPath = fallbackPath
                    }
                } catch {
                    try? FileManager.default.removeItem(atPath: fallbackPath)
                }
            }

            let loadedImage: NSImage?
            if let sp = shotPath {
                loadedImage = NSImage(contentsOfFile: sp)
                // Only remove files strictly inside temporary directories
                let realSp = URL(fileURLWithPath: sp).resolvingSymlinksInPath().path
                let realTmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
                let tmpSlash = realTmp.hasSuffix("/") ? realTmp : (realTmp + "/")
                if realSp.hasPrefix("/private/tmp/") || realSp.hasPrefix(tmpSlash) {
                    try? FileManager.default.removeItem(atPath: realSp)
                }
            } else {
                loadedImage = nil
            }

            DispatchQueue.main.async {
                self.shooting = false
                self.shotButton.isEnabled = true
                if let img = loadedImage, img.size.width > 1 {
                    self.previewView.image = img
                    self.previewPlaceholder.isHidden = true
                    let stateHint: String
                    if let m = mirrorState {
                        stateHint = (m != 0)
                            ? "Skypro 保护已开启 → 防截屏窗口应完整可见"
                            : "Skypro 保护已暂停 → 防截屏窗口应已隐身"
                    } else {
                        stateHint = "开着 Skypro 应完整可见，关掉后窗口将隐身"
                    }
                    self.statusLabel.stringValue = "截屏完成（点击右侧预览可放大）— \(stateHint)"
                    self.appendSystemLog("实测截屏完成 \(Int(img.size.width))x\(Int(img.size.height))\(viaSkypro ? "（通过 Skypro 截屏）" : "") — \(stateHint)")
                } else {
                    self.statusLabel.stringValue = "截屏失败（请确认 Skypro 已开启并授予屏幕录制权限）"
                    self.appendSystemLog("实测截屏失败：未生成图像")
                }
            }
        }
    }

    @objc private func onClickPreview() {
        guard let img = previewView.image else { return }
        if previewZoomWindow == nil {
            let pw = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            pw.isReleasedWhenClosed = false
            pw.title = "实测截屏对比预览"
            let iv = NSImageView(frame: pw.contentView?.bounds ?? .zero)
            iv.autoresizingMask = [.width, .height]
            iv.imageScaling = .scaleProportionallyUpOrDown
            pw.contentView?.addSubview(iv)
            previewZoomWindow = pw
            previewZoomImageView = iv
        }
        previewZoomImageView?.image = img
        previewZoomWindow?.center()
        previewZoomWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func onSimulateSyntheticClick() {
        // Post a synthetic CGEvent left click at the center of the click target pad after physical mouse-up settles.
        // Skypro OFF -> caught as 🚨合成/告警 (f41=PID, f87=0)
        // Skypro ON  -> intercepted & re-emitted via Kernel Virtual HID as ✅硬件/放行 (f41=0, f87=0x...)
        guard let cv = window.contentView else { return }
        let padCenterInWin = clickPad.convert(NSPoint(x: clickPad.bounds.midX, y: clickPad.bounds.midY), to: cv)
        let screenPtAppKit = window.convertPoint(toScreen: padCenterInWin)
        let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main
        let primaryH = primaryScreen?.frame.height ?? 967.0
        let cgPt = CGPoint(x: screenPtAppKit.x, y: primaryH - screenPtAppKit.y)

        statusLabel.stringValue = "180ms 后向点击靶区发送模拟软件点击（对比 Skypro 开关前后判定结果）…"
        appendSystemLog("准备发送模拟软件点击 CGEventPost(.cghidEventTap) → (\(Int(cgPt.x)), \(Int(cgPt.y)))")

        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self = self else { return }
            // Prefer Skypro's control socket so SkyproTester needs ZERO separate Accessibility permission.
            if let reply = self.sendSkyproCommand(["cmd": "synth_click", "x": Double(cgPt.x), "y": Double(cgPt.y)]),
               (reply["ok"] as? Bool) == true {
                let mode = (reply["mode"] as? String) ?? "?"
                DispatchQueue.main.async {
                    self.appendSystemLog("已触发跨进程模拟软件点击（Skypro 当前模式=\(mode)）")
                }
                return
            }

            // Fallback for standalone launch when Skypro is not running.
            DispatchQueue.main.async {
                guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: cgPt, mouseButton: .left),
                      let up   = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,   mouseCursorPosition: cgPt, mouseButton: .left) else {
                    return
                }
                down.post(tap: .cghidEventTap)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                    up.post(tap: .cghidEventTap)
                }
            }
        }
    }

    // MARK: - Log Utilities

    @objc private func onCopyLogs() {
        flushLogDisplay()
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(logTextView.string, forType: .string)
        statusLabel.stringValue = "已复制全部事件日志到剪贴板"
    }

    @objc func onClearLogs() {
        logDisplayTimer?.invalidate()
        logDisplayTimer = nil
        pendingLogLines.removeAll(keepingCapacity: true)
        displayedLengths.removeAll(keepingCapacity: true)
        logTextView.string = ""
        logPinnedToBottom = true
        isUserScrollingLog = false
        pendingUnreadLogs = 0
        updateScrollToBottomButton()
        totalEvents = 0
        passEvents = 0
        syntheticEvents = 0
        noDeviceEvents = 0
        userDataEvents = 0
        nonEventActions = 0
        lastPointerRecord = nil
        lastKeyRecord = nil
        lastModifierRecord = nil
        clickPad.clearMarkers()
        logWriter.reset()
        updateStatsLabel()
        verdictBanner.layer?.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.14, blue: 0.19, alpha: 1.0).cgColor
        verdictBanner.layer?.borderColor = NSColor(calibratedWhite: 0.30, alpha: 1.0).cgColor
        verdictTitleLabel.stringValue = "日志已清空 — 等待下一次点击或键盘输入…"
        verdictDetailLabel.stringValue = "原生硬件放行规则：f41 == 0 && f87 != 0 && f42 == 0"
        statusLabel.stringValue = "已清空事件日志与计数"
    }

    private func displayWidth(_ s: String) -> Int {
        var w = 0
        for scalar in s.unicodeScalars {
            w += (scalar.value > 0x7F) ? 2 : 1
        }
        return w
    }

    private func pad(_ s: String, _ width: Int) -> String {
        let w = displayWidth(s)
        if w >= width { return s }
        return s + String(repeating: " ", count: width - w)
    }

    private func appendSystemLog(_ msg: String) {
        let timeStr = timeFormatter.string(from: Date())
        appendLogLine("\(timeStr) [ℹ️系统] \(msg)", color: NSColor(calibratedWhite: 0.72, alpha: 1.0))
    }

    func appendLogLine(_ line: String, color: NSColor) {
        // Record each event immediately. Only the visual updates share a frame.
        logWriter.appendLineAsync(line)
        pendingLogLines.append((line, color))
        guard logDisplayTimer == nil else { return }
        let hz = window.screen?.maximumFramesPerSecond ?? 60
        let deadline = Date(timeIntervalSinceNow: 1 / Double(max(60, hz)))
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            self?.flushLogDisplay()
        }
        logDisplayTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func flushLogDisplay() {
        logDisplayTimer?.invalidate()
        logDisplayTimer = nil
        guard !pendingLogLines.isEmpty, let storage = logTextView.textStorage else { return }
        let lines = pendingLogLines
        pendingLogLines = []
        updateStatsLabel()
        let hasSelection = logTextView.selectedRange().length > 0
        let mouseDownInLog: Bool = {
            guard let win = window, win.isVisible, NSEvent.pressedMouseButtons != 0 else { return false }
            let pt = win.convertPoint(fromScreen: NSEvent.mouseLocation)
            let local = logScrollView.convert(pt, from: nil)
            return logScrollView.bounds.contains(local)
        }()
        let atBottom = isLogScrolledNearBottom()
        // Noncontiguous text layout can refine the estimated document height
        // between batches. Keep following until the scroll observer unpins us.
        let shouldAutoScroll = logPinnedToBottom && !isUserScrollingLog && !hasSelection && !mouseDownInLog

        let prevProg = isProgrammaticLogScroll
        isProgrammaticLogScroll = true
        defer { isProgrammaticLogScroll = prevProg }
        storage.beginEditing()
        for (line, color) in lines {
            let attr = NSAttributedString(string: line + "\n", attributes: [
                .font: logFont, .foregroundColor: color
            ])
            storage.append(attr)
            displayedLengths.append(attr.length)
        }
        storage.endEditing()
        if shouldAutoScroll {
            trimExcessLogLinesIfAllowed(limit: maxLogLines, preserveScrollPosition: false)
            scrollLogToBottomProgrammatically()
            if !scrollToBottomBtn.isHidden {
                pendingUnreadLogs = 0
                scrollToBottomBtn.isHidden = true
            }
        } else {
            if logLineCount > maxPausedLogLines && !hasSelection {
                trimExcessLogLinesIfAllowed(limit: maxPausedLogLines, preserveScrollPosition: true)
            }
            // Only unpin permanently if user actually scrolled away from bottom; transient click/selection
            // pauses this append without trapping the view when the user releases at the bottom.
            if !atBottom {
                logPinnedToBottom = false
                pendingUnreadLogs += lines.count
                updateScrollToBottomButton()
            }
        }
    }
}
