import AppKit
import CoreGraphics
import SwiftUI

// Borderless NSPanel anchored directly under the macOS menu bar status icon
private final class SkyproPopoverPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

@MainActor
final class SkyProAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let viewModel = SkyProViewModel()
    private let inputActivity = InputActivity()

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var updateMenuItem: NSMenuItem?
    private var updateSepItem: NSMenuItem?
    private var toggleAllMenuItem: NSMenuItem?
    private var checkUpdateMenuItem: NSMenuItem?
    private var quitMenuItem: NSMenuItem?

    private var mainPanel: SkyproPopoverPanel?
    private var hostingView: NSHostingView<SkyProRootView>?
    private var lastPanelReadyState: Bool?
    private var lastPanelUpdateCardVisible = false
    private var lastPanelToastVisible = false
    private var lastPanelDisclaimerVisible = false
    private var panelLayoutPending = false
    private var workspaceObserver: NSObjectProtocol?
    private var statusWinMoveObserver: NSObjectProtocol?
    private var screenChangeObserver: NSObjectProtocol?
    private var outsideClickMonitor: Any?
    private var lastPanelShownTime: TimeInterval = 0
    private var lastPanelHiddenTime: TimeInterval = 0

    // Menu bar icon assets: hollow outline (0/2) + half filled (1/2) + solid black filled (2/2), zero timers!
    private var idleMenuBarIcon: NSImage?
    private var halfFilledMenuBarIcon: NSImage?
    private var activeSolidMenuBarIcon: NSImage?

    func applicationDidFinishLaunching(_ notification: Notification) {
        sdCoreBootstrap()

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                sdCoreSetFrontmostPid(app.processIdentifier)
            }
        }

        // Actively request missing OS permissions on startup (deferred until disclaimer is accepted)
        if viewModel.disclaimerAccepted {
            requestMissingPermissionsIfNeeded()
        }

        viewModel.onSnapshotUpdated = { [weak self] vm in
            self?.inputActivity.update(ready: vm.allReady, inputEnabled: vm.vhidInputEnabled)
            self?.syncMenuAndWindow(vm)
        }
        viewModel.onDisclaimerAccepted = { [weak self] in
            self?.requestMissingPermissionsIfNeeded()
            self?.viewModel.refreshNow(forceNotify: true)
        }
        viewModel.onUpdateReadyToPresent = { [weak self] in
            guard let self = self else { return }
            if self.mainPanel?.isVisible != true {
                self.showAnchoredPanel()
            } else {
                self.schedulePanelLayout()
            }
        }
        L10n.shared.onChanged = { [weak self] in
            guard let self = self else { return }
            self.syncMenuAndWindow(self.viewModel)
        }

        setupMainAppMenu()
        setupStatusItem()
        viewModel.start()

        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePanelLayout() }
        }

        // macOS places NSStatusItem windows asynchronously after launch; show immediately
        // near top-right and snap cleanly under the status icon as soon as its frame settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.showAnchoredPanel()
            self?.observeStatusItemWindow()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
            self?.observeStatusItemWindow()
            if self?.mainPanel?.isVisible == true {
                self?.reanchorPanel(animate: false)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Clicking the Dock icon behaves just like clicking the status bar icon:
        // opens anchored right beneath the status bar icon (or toggles closed if already open).
        let now = ProcessInfo.processInfo.systemUptime
        if let p = mainPanel, p.isVisible {
            if (now - lastPanelShownTime) > 0.35 {
                hideAnchoredPanel()
            }
        } else if (now - lastPanelHiddenTime) > 0.35 {
            showAnchoredPanel()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        viewModel.onSnapshotUpdated = nil
        inputActivity.stop()
        removeOutsideClickMonitor()
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceObserver = nil
        }
        if let obs = statusWinMoveObserver {
            NotificationCenter.default.removeObserver(obs)
            statusWinMoveObserver = nil
        }
        if let obs = screenChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            screenChangeObserver = nil
        }
        viewModel.stop()
        sdCoreShutdown()
    }

    private func observeStatusItemWindow() {
        guard statusWinMoveObserver == nil, let btnWin = statusItem?.button?.window else { return }
        statusWinMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: btnWin,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.mainPanel?.isVisible == true else { return }
                self.reanchorPanel(animate: false, refit: false)
            }
        }
    }

    private func requestMissingPermissionsIfNeeded() {
        var snap = SkyProStatusSnapshot()
        sdCorePollSnapshot(&snap)
        if snap.screenRecordingGranted == 0 {
            sdCoreRequestScreenRecordingPermission()
        }
        if snap.accessibilityGranted == 0 {
            sdCoreRequestAccessibilityPermission()
        }
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, let p = self.mainPanel, p.isVisible else { return }
                guard self.viewModel.allReady && !self.viewModel.isDriverBusy && !self.viewModel.isInstallingUpdate && !self.viewModel.isDisclaimerVisible else { return }
                let mouseLoc = NSEvent.mouseLocation
                if p.frame.contains(mouseLoc) { return }
                if let btn = self.statusItem?.button, let bw = btn.window {
                    let btnScreen = bw.convertToScreen(btn.convert(btn.bounds, to: nil))
                    if btnScreen.insetBy(dx: -4, dy: -4).contains(mouseLoc) { return }
                }
                self.hideAnchoredPanel()
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let mon = outsideClickMonitor {
            NSEvent.removeMonitor(mon)
            outsideClickMonitor = nil
        }
    }

    // MARK: - App Menu (for Dock / Cmd+Q / Cmd+W)

    private func setupMainAppMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: "Skypro")
        let hideItem = NSMenuItem(title: "Hide Panel", action: #selector(onHidePanelShortcut), keyEquivalent: "w")
        hideItem.target = self
        appMenu.addItem(hideItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Skypro", action: #selector(onQuitMenu), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func onHidePanelShortcut() {
        hideAnchoredPanel()
    }

    // MARK: - Menu Bar Icon (Hollow 0/2 · Half-Filled 1/2 · Solid Black 2/2)

    private func drawPilotPlaneIcon(fillState: MenuBarFillState) -> NSImage {
        let img = NSImage(size: NSSize(width: 22, height: 17), flipped: false) { dstRect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let rect = dstRect.insetBy(dx: 0.6, dy: 0.6)
            let w = rect.width
            let h = rect.height
            let ox = rect.origin.x
            let oy = rect.origin.y

            // Remap original vector bounds cleanly to match native macOS menu bar icon optical weight
            func pt(_ nx: CGFloat, _ ny: CGFloat) -> CGPoint {
                let ux = (nx - 0.07) / 0.86
                let uy = (ny - 0.13) / 0.66
                return CGPoint(x: ox + (1.0 - ux) * w, y: oy + uy * h)
            }

            func drawSolidFillShapes() {
                // 1) Solid filled fuselage
                ctx.beginPath()
                ctx.move(to: pt(0.60, 0.50))
                ctx.addLine(to: pt(0.74, 0.49))
                ctx.addCurve(to: pt(0.75, 0.30), control1: pt(0.845, 0.475), control2: pt(0.845, 0.315))
                ctx.addCurve(to: pt(0.16, 0.37), control1: pt(0.55, 0.285), control2: pt(0.32, 0.31))
                ctx.addLine(to: pt(0.10, 0.55))
                ctx.addQuadCurve(to: pt(0.20, 0.56), control: pt(0.125, 0.615))
                ctx.addLine(to: pt(0.27, 0.46))
                ctx.addLine(to: pt(0.37, 0.47))
                ctx.closePath()
                ctx.fillPath()

                // 2) Solid filled lower wing
                ctx.beginPath()
                ctx.move(to: pt(0.56, 0.30))
                ctx.addLine(to: pt(0.41, 0.16))
                ctx.addQuadCurve(to: pt(0.35, 0.21), control: pt(0.34, 0.16))
                ctx.addLine(to: pt(0.42, 0.31))
                ctx.closePath()
                ctx.fillPath()

                // 3) Solid filled pilot head
                ctx.beginPath()
                ctx.addArc(center: pt(0.49, 0.675), radius: 1.95, startAngle: 0, endAngle: .pi * 2, clockwise: false)
                ctx.fillPath()
            }

            ctx.saveGState()
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setStrokeColor(NSColor.black.cgColor)

            let lw: CGFloat   = 1.30
            let thin: CGFloat = 1.12

            switch fillState {
            case .hollow:
                break
            case .half:
                // Exact 50/50 vertical clip right through the airplane's midline (front half solid, rear half hollow)
                ctx.saveGState()
                let splitX = round(pt(0.49, 0.5).x * 2.0) / 2.0
                ctx.clip(to: CGRect(x: dstRect.minX, y: dstRect.minY, width: splitX - dstRect.minX, height: dstRect.height))
                drawSolidFillShapes()
                ctx.restoreGState()
            case .full:
                drawSolidFillShapes()
            }

            // Crisp outer line-art strokes (fuselage, wing, propeller, pilot, scarf)
            ctx.setLineWidth(lw)
            ctx.beginPath()
            ctx.move(to: pt(0.60, 0.50))
            ctx.addLine(to: pt(0.74, 0.49))
            ctx.addCurve(to: pt(0.75, 0.30), control1: pt(0.845, 0.475), control2: pt(0.845, 0.315))
            ctx.addCurve(to: pt(0.16, 0.37), control1: pt(0.55, 0.285), control2: pt(0.32, 0.31))
            ctx.addLine(to: pt(0.10, 0.55))
            ctx.addQuadCurve(to: pt(0.20, 0.56), control: pt(0.125, 0.615))
            ctx.addLine(to: pt(0.27, 0.46))
            ctx.addLine(to: pt(0.37, 0.47))
            ctx.strokePath()

            ctx.beginPath()
            ctx.move(to: pt(0.56, 0.30))
            ctx.addLine(to: pt(0.41, 0.16))
            ctx.addQuadCurve(to: pt(0.35, 0.21), control: pt(0.34, 0.16))
            ctx.addLine(to: pt(0.42, 0.31))
            ctx.strokePath()

            ctx.setLineWidth(thin)
            ctx.beginPath()
            ctx.move(to: pt(0.83, 0.395))
            ctx.addLine(to: pt(0.885, 0.395))
            ctx.move(to: pt(0.895, 0.235))
            ctx.addLine(to: pt(0.895, 0.555))
            ctx.strokePath()

            ctx.setLineWidth(lw * 0.92)
            ctx.beginPath()
            ctx.addArc(center: pt(0.49, 0.675), radius: 1.80, startAngle: 0, endAngle: .pi * 2, clockwise: false)
            ctx.strokePath()

            ctx.beginPath()
            ctx.move(to: pt(0.485, 0.595))
            ctx.addLine(to: pt(0.475, 0.465))
            ctx.move(to: pt(0.485, 0.56))
            ctx.addLine(to: pt(0.575, 0.525))
            ctx.strokePath()

            ctx.setLineWidth(thin * 0.95)
            ctx.beginPath()
            ctx.move(to: pt(0.44, 0.595))
            ctx.addCurve(to: pt(0.255, 0.655), control1: pt(0.375, 0.63), control2: pt(0.32, 0.61))
            ctx.strokePath()

            ctx.restoreGState()
            return true
        }
        img.isTemplate = true
        return img
    }

    private func prepareMenuBarIcons() {
        idleMenuBarIcon = drawPilotPlaneIcon(fillState: .hollow)
        halfFilledMenuBarIcon = drawPilotPlaneIcon(fillState: .half)
        activeSolidMenuBarIcon = drawPilotPlaneIcon(fillState: .full)
    }

    private func updateMenuBarIconState(_ fillState: MenuBarFillState) {
        let target: NSImage?
        switch fillState {
        case .hollow: target = idleMenuBarIcon
        case .half:   target = halfFilledMenuBarIcon
        case .full:   target = activeSolidMenuBarIcon
        }
        if statusItem?.button?.image !== target {
            statusItem?.button?.image = target
        }
    }

    private func setupStatusItem() {
        prepareMenuBarIcons()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = idleMenuBarIcon
        item.button?.target = self
        item.button?.action = #selector(onStatusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item

        let menu = NSMenu()
        menu.autoenablesItems = false

        let updItem = NSMenuItem(title: "", action: #selector(onOpenUpdateMenu), keyEquivalent: "")
        updItem.target = self
        updItem.isHidden = true
        menu.addItem(updItem)
        updateMenuItem = updItem

        let updSep = NSMenuItem.separator()
        updSep.isHidden = true
        menu.addItem(updSep)
        updateSepItem = updSep

        let toggleItem = NSMenuItem(title: "", action: #selector(onToggleAllMenu), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)
        toggleAllMenuItem = toggleItem

        let chkItem = NSMenuItem(title: "", action: #selector(onCheckUpdatesMenu), keyEquivalent: "")
        chkItem.target = self
        menu.addItem(chkItem)
        checkUpdateMenuItem = chkItem

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "", action: #selector(onQuitMenu), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        quitMenuItem = quitItem

        statusMenu = menu
    }

    private func syncMenuAndWindow(_ vm: SkyProViewModel) {
        let l = L10n.shared

        let protectionActive = vm.isProtectionActive
        let fillState = vm.menuBarFillState
        updateMenuBarIconState(fillState)

        switch fillState {
        case .full:
            statusItem?.button?.toolTip = l.s("Skypro 全部保护中（左键展开 · 右键菜单）", "Skypro Fully Active (Left-click panel · Right-click menu)")
        case .half:
            statusItem?.button?.toolTip = l.s("Skypro 部分保护中（左键展开 · 右键菜单）", "Skypro Partially Active (Left-click panel · Right-click menu)")
        case .hollow:
            statusItem?.button?.toolTip = l.s("Skypro（左键打开面板 · 右键菜单）", "Skypro (Left-click panel · Right-click menu)")
        }

        if let newVer = vm.availableUpdateVersion {
            updateMenuItem?.title = l.s("发现新版本 v\(newVer) — 立即下载", "Update Available v\(newVer) — Download Now")
            updateMenuItem?.isHidden = false
            updateSepItem?.isHidden = false
        } else {
            updateMenuItem?.isHidden = true
            updateSepItem?.isHidden = true
        }

        if !vm.allReady {
            toggleAllMenuItem?.title = l.s("保护开关（未就绪）", "Protection (Setup Required)")
        } else if protectionActive {
            toggleAllMenuItem?.title = l.s("全部暂停保护", "Pause All Protection")
        } else {
            toggleAllMenuItem?.title = l.s("全部开启保护", "Enable All Protection")
        }
        toggleAllMenuItem?.isEnabled = vm.allReady
        toggleAllMenuItem?.state     = protectionActive ? .on : .off

        checkUpdateMenuItem?.title = l.s("检查更新…", "Check for Updates…")
        quitMenuItem?.title        = l.s("退出 Skypro", "Quit Skypro")

        schedulePanelLayout()
    }

    // Give SwiftUI one run-loop turn to apply all pending changes before measuring.
    private func schedulePanelLayout() {
        guard mainPanel?.isVisible == true, !panelLayoutPending else { return }
        panelLayoutPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.panelLayoutPending = false
            guard self.mainPanel?.isVisible == true else { return }
            let cardVisible = self.viewModel.updateDownloadState.showsCard
            let toastVisible = !(self.viewModel.toastMessage ?? "").isEmpty
            let disclaimerVisible = self.viewModel.isDisclaimerVisible
            let shouldAnimate = (self.lastPanelReadyState != self.viewModel.allReady) ||
                                (self.lastPanelUpdateCardVisible != cardVisible) ||
                                (self.lastPanelToastVisible != toastVisible) ||
                                (self.lastPanelDisclaimerVisible != disclaimerVisible)
            self.lastPanelUpdateCardVisible = cardVisible
            self.lastPanelToastVisible = toastVisible
            self.lastPanelDisclaimerVisible = disclaimerVisible
            self.reanchorPanel(animate: shouldAnimate)
        }
    }

    // MARK: - Status-Bar Anchored Panel

    private func ensurePanel() -> SkyproPopoverPanel {
        if let p = mainPanel {
            return p
        }
        let p = SkyproPopoverPanel(
            contentRect: NSRect(x: 0, y: 0, width: SkyProWindowMetrics.width, height: 260),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.appearance = NSAppearance(named: .aqua)
        p.delegate = self
        p.onEscape = { [weak self] in
            self?.hideAnchoredPanel()
        }

        let host = NSHostingView(rootView: SkyProRootView(vm: viewModel))
        if #available(macOS 13.3, *) {
            host.safeAreaRegions = []
        }
        // showAnchoredPanel measures the attached host after refreshing the model.
        host.frame = NSRect(origin: .zero, size: p.frame.size)
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        hostingView = host
        mainPanel = p
        return p
    }

    private func computeAnchoredFrame(forWidth w: CGFloat, height h: CGFloat) -> NSRect {
        let size = CGSize(width: w, height: h)

        if let btn = statusItem?.button, let btnWin = btn.window {
            let btnRectInWin = btn.convert(btn.bounds, to: nil)
            let btnScreen = btnWin.convertToScreen(btnRectInWin)
            let screen = btnWin.screen
                ?? NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: btnScreen.midX, y: btnScreen.midY)) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
            let visible = screen?.visibleFrame ?? PanelGeometry.defaultFrame
            if let frame = PanelGeometry.anchoredFrame(size: size, button: btnScreen,
                                                       screen: screen?.frame ?? visible, visible: visible) {
                return frame
            }
        }

        return PanelGeometry.fallbackFrame(size: size, visible: NSScreen.main?.visibleFrame ?? PanelGeometry.defaultFrame)
    }

    private func reanchorPanel(animate: Bool, refit: Bool = true) {
        guard let p = mainPanel, let host = hostingView else { return }
        var h = p.frame.height
        if refit {
            lastPanelReadyState = viewModel.allReady
            host.layoutSubtreeIfNeeded()
            h = max(140, ceil(host.fittingSize.height))
        }
        let targetFrame = computeAnchoredFrame(forWidth: SkyProWindowMetrics.width, height: h)
        if abs(p.frame.size.height - targetFrame.size.height) > 0.5 {
            p.setFrame(targetFrame, display: true, animate: animate)
            host.frame = NSRect(x: 0, y: 0, width: SkyProWindowMetrics.width, height: h)
        } else if abs(p.frame.origin.x - targetFrame.origin.x) > 0.5 ||
                  abs(p.frame.origin.y - targetFrame.origin.y) > 0.5 {
            p.setFrameOrigin(targetFrame.origin)
        }
    }

    private func showAnchoredPanel() {
        let p = ensurePanel()
        lastPanelShownTime = ProcessInfo.processInfo.systemUptime
        viewModel.setWindowVisible(true)
        viewModel.refreshNow(forceNotify: true)
        reanchorPanel(animate: false)
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
        installOutsideClickMonitor()
    }

    private func hideAnchoredPanel() {
        removeOutsideClickMonitor()
        lastPanelHiddenTime = ProcessInfo.processInfo.systemUptime
        mainPanel?.orderOut(nil)
        viewModel.setWindowVisible(false)
    }

    // MARK: - Menu Actions

    @objc private func onStatusItemClicked() {
        guard let ev = NSApp.currentEvent else { return }
        if ev.type == .rightMouseUp || ev.type == .rightMouseDown {
            hideAnchoredPanel()
            viewModel.refreshNow(forceNotify: true)
            if let menu = statusMenu {
                menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            }
        } else {
            if let p = mainPanel, p.isVisible {
                hideAnchoredPanel()
            } else {
                showAnchoredPanel()
            }
        }
    }

    @objc private func onOpenUpdateMenu() {
        showAnchoredPanel()
        viewModel.startUpdateDownload()
    }

    @objc private func onToggleAllMenu() {
        guard viewModel.disclaimerAccepted && viewModel.allReady else { showAnchoredPanel(); return }
        viewModel.toggleAllProtection()
    }

    @objc private func onCheckUpdatesMenu() {
        viewModel.checkForUpdates(userInitiated: true)
    }

    @objc private func onQuitMenu() {
        NSApp.terminate(nil)
    }
}
